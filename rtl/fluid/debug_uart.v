// FLUID Debug UART Monitor
// Captures token transfers and sends debug info over UART
// Format: ASCII hex for easy reading on any terminal
//
// Output format per token:
//   "Xn:DDDD/PP/TT=VVVVVVVVVVVVVVVV\r\n"
//   X = source (R=ROM, A=ALU_in, O=ALU_out, S=Sink)
//   n = sequence number (0-9, wraps)
//   DDDD = destination (hex)
//   PP = port (hex)
//   TT = type (hex)
//   V... = 64-bit value (hex)

`include "token_defs.vh"

module debug_uart #(
    parameter CLK_DIV = 234  // 27MHz / 115200 = 234
)(
    input  wire clk,
    input  wire rst_n,

    // Token spy inputs (directly tap into buses)
    input  wire [`TOKEN_WIDTH-1:0] rom_token,
    input  wire                    rom_valid,
    input  wire                    rom_ready,

    input  wire [`TOKEN_WIDTH-1:0] alu_in_token,
    input  wire                    alu_in_valid,
    input  wire                    alu_in_ready,

    input  wire [`TOKEN_WIDTH-1:0] alu_out_token,
    input  wire                    alu_out_valid,
    input  wire                    alu_out_ready,

    input  wire [`TOKEN_WIDTH-1:0] sink_in_token,
    input  wire                    sink_in_valid,
    input  wire                    sink_in_ready,

    // Trigger to start sending initial status
    input  wire                    start_trigger,

    // UART output
    output wire                    uart_tx,
    output wire                    busy
);

    // UART transmitter
    reg [7:0] tx_data;
    reg tx_start;
    wire tx_busy;

    uart_tx_simple #(.CLK_DIV(CLK_DIV)) u_tx (
        .clk(clk),
        .rst_n(rst_n),
        .data(tx_data),
        .start(tx_start),
        .tx(uart_tx),
        .busy(tx_busy)
    );

    assign busy = tx_busy;

    // Capture FIFO (simple ring buffer for pending messages)
    // Each entry: 1 byte source + 256 bits token = 33 bytes, but we only need key fields
    // Simplified: store source (8 bits) + dest (16) + port (8) + type (8) + value (64) = 104 bits

    localparam FIFO_DEPTH = 8;
    localparam ENTRY_WIDTH = 8 + 16 + 8 + 8 + 64;  // 104 bits

    reg [ENTRY_WIDTH-1:0] fifo [0:FIFO_DEPTH-1];
    reg [2:0] fifo_wr_ptr;
    reg [2:0] fifo_rd_ptr;
    reg [3:0] fifo_count;

    wire fifo_empty = (fifo_count == 0);
    wire fifo_full = (fifo_count == FIFO_DEPTH);

    // Extract fields from tokens
    wire [15:0] rom_dest = `GET_DEST(rom_token);
    wire [7:0]  rom_port = `GET_PORT(rom_token);
    wire [7:0]  rom_type = `GET_TYPE(rom_token);
    wire [63:0] rom_value = `GET_VALUE(rom_token);

    wire [15:0] alu_in_dest = `GET_DEST(alu_in_token);
    wire [7:0]  alu_in_port = `GET_PORT(alu_in_token);
    wire [7:0]  alu_in_type = `GET_TYPE(alu_in_token);
    wire [63:0] alu_in_value = `GET_VALUE(alu_in_token);

    wire [15:0] alu_out_dest = `GET_DEST(alu_out_token);
    wire [7:0]  alu_out_port = `GET_PORT(alu_out_token);
    wire [7:0]  alu_out_type = `GET_TYPE(alu_out_token);
    wire [63:0] alu_out_value = `GET_VALUE(alu_out_token);

    wire [15:0] sink_in_dest = `GET_DEST(sink_in_token);
    wire [7:0]  sink_in_port = `GET_PORT(sink_in_token);
    wire [7:0]  sink_in_type = `GET_TYPE(sink_in_token);
    wire [63:0] sink_in_value = `GET_VALUE(sink_in_token);

    // Source markers
    localparam SRC_ROM     = 8'h52;  // 'R'
    localparam SRC_ALU_IN  = 8'h41;  // 'A'
    localparam SRC_ALU_OUT = 8'h4F;  // 'O'
    localparam SRC_SINK    = 8'h53;  // 'S'
    localparam SRC_START   = 8'h21;  // '!' for start message

    // Sequence counters
    reg [3:0] rom_seq, alu_in_seq, alu_out_seq, sink_seq;

    // Capture logic - detect rising edge of (valid && ready)
    reg rom_captured, alu_in_captured, alu_out_captured, sink_captured;
    wire rom_transfer = rom_valid && rom_ready;
    wire alu_in_transfer = alu_in_valid && alu_in_ready;
    wire alu_out_transfer = alu_out_valid && alu_out_ready;
    wire sink_in_transfer = sink_in_valid && sink_in_ready;

    // Start message sent flag
    reg start_sent;
    reg start_trigger_d;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fifo_wr_ptr <= 3'd0;
            fifo_count <= 4'd0;
            rom_seq <= 4'd0;
            alu_in_seq <= 4'd0;
            alu_out_seq <= 4'd0;
            sink_seq <= 4'd0;
            rom_captured <= 1'b0;
            alu_in_captured <= 1'b0;
            alu_out_captured <= 1'b0;
            sink_captured <= 1'b0;
            start_sent <= 1'b0;
            start_trigger_d <= 1'b0;
        end else begin
            start_trigger_d <= start_trigger;

            // Capture start message on trigger rising edge
            if (start_trigger && !start_trigger_d && !start_sent && !fifo_full) begin
                fifo[fifo_wr_ptr] <= {SRC_START, 16'hBEEF, 8'h00, 8'h00, 64'hDEAD_CAFE_1234_5678};
                fifo_wr_ptr <= fifo_wr_ptr + 1;
                fifo_count <= fifo_count + 1;
                start_sent <= 1'b1;
            end

            // Capture ROM token transfers
            if (rom_transfer && !rom_captured && !fifo_full) begin
                fifo[fifo_wr_ptr] <= {SRC_ROM, rom_dest, rom_port, rom_type, rom_value};
                fifo_wr_ptr <= fifo_wr_ptr + 1;
                fifo_count <= fifo_count + 1;
                rom_seq <= rom_seq + 1;
                rom_captured <= 1'b1;
            end else if (!rom_transfer) begin
                rom_captured <= 1'b0;
            end

            // Capture ALU input token transfers
            if (alu_in_transfer && !alu_in_captured && !fifo_full) begin
                fifo[fifo_wr_ptr] <= {SRC_ALU_IN, alu_in_dest, alu_in_port, alu_in_type, alu_in_value};
                fifo_wr_ptr <= fifo_wr_ptr + 1;
                fifo_count <= fifo_count + 1;
                alu_in_seq <= alu_in_seq + 1;
                alu_in_captured <= 1'b1;
            end else if (!alu_in_transfer) begin
                alu_in_captured <= 1'b0;
            end

            // Capture ALU output token transfers
            if (alu_out_transfer && !alu_out_captured && !fifo_full) begin
                fifo[fifo_wr_ptr] <= {SRC_ALU_OUT, alu_out_dest, alu_out_port, alu_out_type, alu_out_value};
                fifo_wr_ptr <= fifo_wr_ptr + 1;
                fifo_count <= fifo_count + 1;
                alu_out_seq <= alu_out_seq + 1;
                alu_out_captured <= 1'b1;
            end else if (!alu_out_transfer) begin
                alu_out_captured <= 1'b0;
            end

            // Capture Sink input token transfers
            if (sink_in_transfer && !sink_captured && !fifo_full) begin
                fifo[fifo_wr_ptr] <= {SRC_SINK, sink_in_dest, sink_in_port, sink_in_type, sink_in_value};
                fifo_wr_ptr <= fifo_wr_ptr + 1;
                fifo_count <= fifo_count + 1;
                sink_seq <= sink_seq + 1;
                sink_captured <= 1'b1;
            end else if (!sink_in_transfer) begin
                sink_captured <= 1'b0;
            end

            // Decrement count when transmitter reads
            if (tx_done_pulse && !fifo_empty) begin
                fifo_count <= fifo_count - 1;
            end
        end
    end

    // Transmit state machine
    // Format: "X:DDDD/PP/TT=VVVVVVVVVVVVVVVV\r\n" = 31 chars
    localparam TX_IDLE = 4'd0;
    localparam TX_SRC = 4'd1;
    localparam TX_COLON = 4'd2;
    localparam TX_DEST = 4'd3;
    localparam TX_SLASH1 = 4'd4;
    localparam TX_PORT = 4'd5;
    localparam TX_SLASH2 = 4'd6;
    localparam TX_TYPE = 4'd7;
    localparam TX_EQ = 4'd8;
    localparam TX_VALUE = 4'd9;
    localparam TX_CR = 4'd10;
    localparam TX_LF = 4'd11;
    localparam TX_DONE = 4'd12;

    reg [3:0] tx_state;
    reg [4:0] tx_nibble;  // Which nibble we're sending (0-15 for value)
    reg [ENTRY_WIDTH-1:0] tx_entry;
    reg tx_done_pulse;

    // Extract fields from current entry
    wire [7:0]  entry_src   = tx_entry[ENTRY_WIDTH-1 -: 8];
    wire [15:0] entry_dest  = tx_entry[ENTRY_WIDTH-9 -: 16];
    wire [7:0]  entry_port  = tx_entry[ENTRY_WIDTH-25 -: 8];
    wire [7:0]  entry_type  = tx_entry[ENTRY_WIDTH-33 -: 8];
    wire [63:0] entry_value = tx_entry[63:0];

    // Hex digit converter
    function [7:0] hex_char;
        input [3:0] nibble;
        begin
            if (nibble < 10)
                hex_char = 8'h30 + nibble;  // '0'-'9'
            else
                hex_char = 8'h41 + nibble - 10;  // 'A'-'F'
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_state <= TX_IDLE;
            tx_start <= 1'b0;
            tx_data <= 8'd0;
            tx_nibble <= 5'd0;
            tx_entry <= {ENTRY_WIDTH{1'b0}};
            fifo_rd_ptr <= 3'd0;
            tx_done_pulse <= 1'b0;
        end else begin
            tx_start <= 1'b0;
            tx_done_pulse <= 1'b0;

            case (tx_state)
                TX_IDLE: begin
                    if (!fifo_empty && !tx_busy) begin
                        tx_entry <= fifo[fifo_rd_ptr];
                        fifo_rd_ptr <= fifo_rd_ptr + 1;
                        tx_state <= TX_SRC;
                    end
                end

                TX_SRC: begin
                    if (!tx_busy) begin
                        tx_data <= entry_src;
                        tx_start <= 1'b1;
                        tx_state <= TX_COLON;
                    end
                end

                TX_COLON: begin
                    if (!tx_busy && !tx_start) begin
                        tx_data <= 8'h3A;  // ':'
                        tx_start <= 1'b1;
                        tx_nibble <= 5'd0;
                        tx_state <= TX_DEST;
                    end
                end

                TX_DEST: begin
                    if (!tx_busy && !tx_start) begin
                        case (tx_nibble)
                            0: tx_data <= hex_char(entry_dest[15:12]);
                            1: tx_data <= hex_char(entry_dest[11:8]);
                            2: tx_data <= hex_char(entry_dest[7:4]);
                            3: tx_data <= hex_char(entry_dest[3:0]);
                        endcase
                        tx_start <= 1'b1;
                        if (tx_nibble == 3) begin
                            tx_state <= TX_SLASH1;
                            tx_nibble <= 5'd0;
                        end else begin
                            tx_nibble <= tx_nibble + 1;
                        end
                    end
                end

                TX_SLASH1: begin
                    if (!tx_busy && !tx_start) begin
                        tx_data <= 8'h2F;  // '/'
                        tx_start <= 1'b1;
                        tx_state <= TX_PORT;
                    end
                end

                TX_PORT: begin
                    if (!tx_busy && !tx_start) begin
                        case (tx_nibble)
                            0: tx_data <= hex_char(entry_port[7:4]);
                            1: tx_data <= hex_char(entry_port[3:0]);
                        endcase
                        tx_start <= 1'b1;
                        if (tx_nibble == 1) begin
                            tx_state <= TX_SLASH2;
                            tx_nibble <= 5'd0;
                        end else begin
                            tx_nibble <= tx_nibble + 1;
                        end
                    end
                end

                TX_SLASH2: begin
                    if (!tx_busy && !tx_start) begin
                        tx_data <= 8'h2F;  // '/'
                        tx_start <= 1'b1;
                        tx_state <= TX_TYPE;
                    end
                end

                TX_TYPE: begin
                    if (!tx_busy && !tx_start) begin
                        case (tx_nibble)
                            0: tx_data <= hex_char(entry_type[7:4]);
                            1: tx_data <= hex_char(entry_type[3:0]);
                        endcase
                        tx_start <= 1'b1;
                        if (tx_nibble == 1) begin
                            tx_state <= TX_EQ;
                            tx_nibble <= 5'd0;
                        end else begin
                            tx_nibble <= tx_nibble + 1;
                        end
                    end
                end

                TX_EQ: begin
                    if (!tx_busy && !tx_start) begin
                        tx_data <= 8'h3D;  // '='
                        tx_start <= 1'b1;
                        tx_state <= TX_VALUE;
                    end
                end

                TX_VALUE: begin
                    if (!tx_busy && !tx_start) begin
                        // Send 16 hex digits (64 bits)
                        case (tx_nibble)
                            0:  tx_data <= hex_char(entry_value[63:60]);
                            1:  tx_data <= hex_char(entry_value[59:56]);
                            2:  tx_data <= hex_char(entry_value[55:52]);
                            3:  tx_data <= hex_char(entry_value[51:48]);
                            4:  tx_data <= hex_char(entry_value[47:44]);
                            5:  tx_data <= hex_char(entry_value[43:40]);
                            6:  tx_data <= hex_char(entry_value[39:36]);
                            7:  tx_data <= hex_char(entry_value[35:32]);
                            8:  tx_data <= hex_char(entry_value[31:28]);
                            9:  tx_data <= hex_char(entry_value[27:24]);
                            10: tx_data <= hex_char(entry_value[23:20]);
                            11: tx_data <= hex_char(entry_value[19:16]);
                            12: tx_data <= hex_char(entry_value[15:12]);
                            13: tx_data <= hex_char(entry_value[11:8]);
                            14: tx_data <= hex_char(entry_value[7:4]);
                            15: tx_data <= hex_char(entry_value[3:0]);
                        endcase
                        tx_start <= 1'b1;
                        if (tx_nibble == 15) begin
                            tx_state <= TX_CR;
                            tx_nibble <= 5'd0;
                        end else begin
                            tx_nibble <= tx_nibble + 1;
                        end
                    end
                end

                TX_CR: begin
                    if (!tx_busy && !tx_start) begin
                        tx_data <= 8'h0D;  // '\r'
                        tx_start <= 1'b1;
                        tx_state <= TX_LF;
                    end
                end

                TX_LF: begin
                    if (!tx_busy && !tx_start) begin
                        tx_data <= 8'h0A;  // '\n'
                        tx_start <= 1'b1;
                        tx_state <= TX_DONE;
                    end
                end

                TX_DONE: begin
                    if (!tx_busy && !tx_start) begin
                        tx_done_pulse <= 1'b1;
                        tx_state <= TX_IDLE;
                    end
                end
            endcase
        end
    end

endmodule

// Simple UART TX (standalone version for debug module)
module uart_tx_simple #(
    parameter CLK_DIV = 234
)(
    input  wire clk,
    input  wire rst_n,
    input  wire [7:0] data,
    input  wire start,
    output reg  tx,
    output wire busy
);
    reg [3:0] bit_idx;
    reg [9:0] shift_reg;
    reg [15:0] clk_cnt;
    reg transmitting;

    assign busy = transmitting;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx <= 1'b1;
            transmitting <= 1'b0;
            bit_idx <= 4'd0;
            clk_cnt <= 16'd0;
            shift_reg <= 10'h3FF;
        end else begin
            if (start && !transmitting) begin
                transmitting <= 1'b1;
                shift_reg <= {1'b1, data, 1'b0};
                bit_idx <= 4'd0;
                clk_cnt <= 16'd0;
            end else if (transmitting) begin
                if (clk_cnt == 16'd0) begin
                    tx <= shift_reg[0];
                end
                if (clk_cnt >= CLK_DIV - 1) begin
                    clk_cnt <= 16'd0;
                    if (bit_idx >= 4'd9) begin
                        transmitting <= 1'b0;
                        tx <= 1'b1;
                    end else begin
                        bit_idx <= bit_idx + 1;
                        shift_reg <= {1'b1, shift_reg[9:1]};
                    end
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end
        end
    end
endmodule
