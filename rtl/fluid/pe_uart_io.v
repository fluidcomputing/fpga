// FLUID UART I/O Processing Element
// Dual-mode UART: debug sniffer OR proper output sink
//
// Mode 0 (DEBUG):  Sniffs token buses, outputs all transfers
// Mode 1 (OUTPUT): Proper sink PE, outputs only received tokens
//
// Output format:
//   DEBUG:  "X:DDDD/PP/TT=VVVVVVVVVVVVVVVV\r\n"
//   OUTPUT: "OUT:VVVVVVVVVVVVVVVV\r\n" (just the value, human readable)

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_uart_io #(
    parameter [15:0] PE_ID   = 16'hC000,  // UART class
    parameter        CLK_DIV = 234        // 27MHz / 115200 = 234
)(
    input  wire clk,
    input  wire rst_n,

    // Mode select (directly from switch/pin)
    // 0 = DEBUG mode (sniff buses)
    // 1 = OUTPUT mode (proper sink)
    input  wire mode,

    // === OUTPUT MODE: Token input interface ===
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,

    // === DEBUG MODE: Bus sniff inputs ===
    input  wire [`TOKEN_WIDTH-1:0] dbg_token_a,
    input  wire                    dbg_valid_a,
    input  wire                    dbg_ready_a,
    input  wire [7:0]              dbg_label_a,  // ASCII label e.g. 'R', 'A'

    input  wire [`TOKEN_WIDTH-1:0] dbg_token_b,
    input  wire                    dbg_valid_b,
    input  wire                    dbg_ready_b,
    input  wire [7:0]              dbg_label_b,

    input  wire [`TOKEN_WIDTH-1:0] dbg_token_c,
    input  wire                    dbg_valid_c,
    input  wire                    dbg_ready_c,
    input  wire [7:0]              dbg_label_c,

    input  wire [`TOKEN_WIDTH-1:0] dbg_token_d,
    input  wire                    dbg_valid_d,
    input  wire                    dbg_ready_d,
    input  wire [7:0]              dbg_label_d,

    // UART output
    output wire uart_tx,
    output wire busy
);

    // ========================================================================
    // UART Transmitter (shared)
    // ========================================================================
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

    // ========================================================================
    // FIFO for pending messages
    // ========================================================================
    localparam FIFO_DEPTH = 8;
    localparam ENTRY_WIDTH = 8 + 16 + 8 + 8 + 64 + 1;  // label + dest + port + type + value + mode_flag

    reg [ENTRY_WIDTH-1:0] fifo [0:FIFO_DEPTH-1];
    reg [2:0] fifo_wr_ptr;
    reg [2:0] fifo_rd_ptr;
    reg [3:0] fifo_count;

    wire fifo_empty = (fifo_count == 0);
    wire fifo_full = (fifo_count >= FIFO_DEPTH - 1);  // Leave margin for safety

    // ========================================================================
    // OUTPUT MODE: Accept tokens as sink
    // ========================================================================
    wire [15:0] in_dest = `GET_DEST(in_token);
    wire token_for_us = (in_dest == PE_ID) || (in_dest == `PE_ID_SINK);

    // Ready in output mode when FIFO has space
    assign in_ready = mode && token_for_us && !fifo_full;

    // ========================================================================
    // DEBUG MODE: Capture bus transfers
    // ========================================================================
    reg [3:0] captured;  // Edge detection for each debug input
    wire transfer_a = dbg_valid_a && dbg_ready_a;
    wire transfer_b = dbg_valid_b && dbg_ready_b;
    wire transfer_c = dbg_valid_c && dbg_ready_c;
    wire transfer_d = dbg_valid_d && dbg_ready_d;

    // ========================================================================
    // FIFO Write Logic
    // ========================================================================
    reg tx_done_pulse;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fifo_wr_ptr <= 3'd0;
            fifo_count <= 4'd0;
            captured <= 4'd0;
        end else begin
            // Update count on read
            if (tx_done_pulse && !fifo_empty) begin
                fifo_count <= fifo_count - 1;
            end

            if (mode) begin
                // OUTPUT MODE: Capture incoming tokens
                if (in_valid && in_ready && !fifo_full) begin
                    fifo[fifo_wr_ptr] <= {
                        8'h4F,  // 'O' for output
                        `GET_DEST(in_token),
                        `GET_PORT(in_token),
                        `GET_TYPE(in_token),
                        `GET_VALUE(in_token),
                        1'b1    // mode flag: output format
                    };
                    fifo_wr_ptr <= fifo_wr_ptr + 1;
                    fifo_count <= fifo_count + (tx_done_pulse ? 0 : 1);
                end
            end else begin
                // DEBUG MODE: Capture bus transfers (priority: A > B > C > D)
                if (transfer_a && !captured[0] && !fifo_full) begin
                    fifo[fifo_wr_ptr] <= {
                        dbg_label_a,
                        `GET_DEST(dbg_token_a),
                        `GET_PORT(dbg_token_a),
                        `GET_TYPE(dbg_token_a),
                        `GET_VALUE(dbg_token_a),
                        1'b0    // mode flag: debug format
                    };
                    fifo_wr_ptr <= fifo_wr_ptr + 1;
                    fifo_count <= fifo_count + (tx_done_pulse ? 0 : 1);
                    captured[0] <= 1'b1;
                end else if (!transfer_a) begin
                    captured[0] <= 1'b0;
                end

                if (transfer_b && !captured[1] && !fifo_full) begin
                    fifo[fifo_wr_ptr] <= {
                        dbg_label_b,
                        `GET_DEST(dbg_token_b),
                        `GET_PORT(dbg_token_b),
                        `GET_TYPE(dbg_token_b),
                        `GET_VALUE(dbg_token_b),
                        1'b0
                    };
                    fifo_wr_ptr <= fifo_wr_ptr + 1;
                    fifo_count <= fifo_count + (tx_done_pulse ? 0 : 1);
                    captured[1] <= 1'b1;
                end else if (!transfer_b) begin
                    captured[1] <= 1'b0;
                end

                if (transfer_c && !captured[2] && !fifo_full) begin
                    fifo[fifo_wr_ptr] <= {
                        dbg_label_c,
                        `GET_DEST(dbg_token_c),
                        `GET_PORT(dbg_token_c),
                        `GET_TYPE(dbg_token_c),
                        `GET_VALUE(dbg_token_c),
                        1'b0
                    };
                    fifo_wr_ptr <= fifo_wr_ptr + 1;
                    fifo_count <= fifo_count + (tx_done_pulse ? 0 : 1);
                    captured[2] <= 1'b1;
                end else if (!transfer_c) begin
                    captured[2] <= 1'b0;
                end

                if (transfer_d && !captured[3] && !fifo_full) begin
                    fifo[fifo_wr_ptr] <= {
                        dbg_label_d,
                        `GET_DEST(dbg_token_d),
                        `GET_PORT(dbg_token_d),
                        `GET_TYPE(dbg_token_d),
                        `GET_VALUE(dbg_token_d),
                        1'b0
                    };
                    fifo_wr_ptr <= fifo_wr_ptr + 1;
                    fifo_count <= fifo_count + (tx_done_pulse ? 0 : 1);
                    captured[3] <= 1'b1;
                end else if (!transfer_d) begin
                    captured[3] <= 1'b0;
                end
            end
        end
    end

    // ========================================================================
    // Transmit State Machine
    // ========================================================================
    // DEBUG format:  "X:DDDD/PP/TT=VVVVVVVVVVVVVVVV\r\n" (31 chars)
    // OUTPUT format: "=VVVVVVVVVVVVVVVV\r\n" (19 chars, simpler)

    localparam TX_IDLE   = 4'd0;
    localparam TX_LABEL  = 4'd1;
    localparam TX_COLON  = 4'd2;
    localparam TX_DEST   = 4'd3;
    localparam TX_SLASH1 = 4'd4;
    localparam TX_PORT   = 4'd5;
    localparam TX_SLASH2 = 4'd6;
    localparam TX_TYPE   = 4'd7;
    localparam TX_EQ     = 4'd8;
    localparam TX_VALUE  = 4'd9;
    localparam TX_CR     = 4'd10;
    localparam TX_LF     = 4'd11;
    localparam TX_DONE   = 4'd12;

    reg [3:0] tx_state;
    reg [4:0] tx_nibble;
    reg [ENTRY_WIDTH-1:0] tx_entry;

    // Extract fields from current entry
    wire [7:0]  entry_label = tx_entry[ENTRY_WIDTH-1 -: 8];
    wire [15:0] entry_dest  = tx_entry[ENTRY_WIDTH-9 -: 16];
    wire [7:0]  entry_port  = tx_entry[ENTRY_WIDTH-25 -: 8];
    wire [7:0]  entry_type  = tx_entry[ENTRY_WIDTH-33 -: 8];
    wire [63:0] entry_value = tx_entry[64:1];
    wire        entry_mode  = tx_entry[0];  // 1 = output format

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
                        tx_state <= TX_LABEL;
                    end
                end

                TX_LABEL: begin
                    if (!tx_busy) begin
                        tx_data <= entry_label;
                        tx_start <= 1'b1;
                        tx_state <= TX_COLON;
                    end
                end

                TX_COLON: begin
                    if (!tx_busy && !tx_start) begin
                        tx_data <= 8'h3A;  // ':'
                        tx_start <= 1'b1;
                        tx_nibble <= 5'd0;
                        // In output mode, skip to value
                        if (entry_mode)
                            tx_state <= TX_VALUE;
                        else
                            tx_state <= TX_DEST;
                    end
                end

                TX_DEST: begin
                    if (!tx_busy && !tx_start) begin
                        case (tx_nibble[1:0])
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
                        case (tx_nibble[0])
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
                        case (tx_nibble[0])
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
                        case (tx_nibble[3:0])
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
