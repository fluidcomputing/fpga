// FLUID add.json Demo Top Level
// Validates: 2 + 3 = 5
// Tang Primer 20K with Dock ext-board

`include "token_defs.vh"

module top_add (
    input  wire clk,          // 27 MHz
    input  wire btn_start,    // Button to start (directly accent low)
    output wire [5:0] led,    // Status LEDs
    output wire uart_tx       // UART TX for result output
);

    // Reset generation (simple power-on reset)
    reg [7:0] rst_cnt = 8'd0;
    wire rst_n = (rst_cnt == 8'hFF);
    always @(posedge clk) begin
        if (rst_cnt != 8'hFF)
            rst_cnt <= rst_cnt + 1;
    end

    // Button debounce and edge detect
    reg [2:0] btn_sync;
    reg btn_prev;
    wire btn_pressed = btn_sync[2] && !btn_prev;
    always @(posedge clk) begin
        btn_sync <= {btn_sync[1:0], !btn_start};  // Invert (directly accent low)
        btn_prev <= btn_sync[2];
    end

    // Auto-start after reset (for testing without button)
    reg auto_started;
    reg start_pulse;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            auto_started <= 1'b0;
            start_pulse <= 1'b0;
        end else begin
            start_pulse <= 1'b0;
            if (!auto_started) begin
                auto_started <= 1'b1;
                start_pulse <= 1'b1;
            end else if (btn_pressed) begin
                start_pulse <= 1'b1;
            end
        end
    end

    // Token ROM
    wire [`TOKEN_WIDTH-1:0] rom_token;
    wire rom_valid, rom_ready, rom_done;
    wire [3:0] rom_idx;

    token_rom #(.NUM_TOKENS(3)) u_rom (
        .clk(clk),
        .rst_n(rst_n),
        .start(start_pulse),
        .out_token(rom_token),
        .out_valid(rom_valid),
        .out_ready(rom_ready),
        .done(rom_done),
        .token_idx(rom_idx)
    );

    // Router
    wire [`TOKEN_WIDTH-1:0] alu_in_token, sink_in_token;
    wire alu_in_valid, alu_in_ready;
    wire sink_in_valid, sink_in_ready;

    wire [`TOKEN_WIDTH-1:0] alu_out_token;
    wire alu_out_valid, alu_out_ready;

    router u_router (
        .clk(clk),
        .rst_n(rst_n),
        // From ROM
        .in0_token(rom_token),
        .in0_valid(rom_valid),
        .in0_ready(rom_ready),
        // From ALU output (feedback)
        .in1_token(alu_out_token),
        .in1_valid(alu_out_valid),
        .in1_ready(alu_out_ready),
        // To ALU
        .alu_token(alu_in_token),
        .alu_valid(alu_in_valid),
        .alu_ready(alu_in_ready),
        // To Sink
        .sink_token(sink_in_token),
        .sink_valid(sink_in_valid),
        .sink_ready(sink_in_ready)
    );

    // ALU PE
    pe_alu #(
        .PE_ID(16'h1000),
        .OUTPUT_DEST(16'hFFFF),  // -> Sink
        .OUTPUT_PORT(8'd0)
    ) u_alu (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(alu_in_token),
        .in_valid(alu_in_valid),
        .in_ready(alu_in_ready),
        .out_token(alu_out_token),
        .out_valid(alu_out_valid),
        .out_ready(alu_out_ready)
    );

    // Sink PE
    wire [`TOKEN_WIDTH-1:0] sink_out_token;
    wire sink_out_valid, sink_out_ready;
    wire [3:0] sink_count;

    pe_sink #(.DEPTH(8)) u_sink (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(sink_in_token),
        .in_valid(sink_in_valid),
        .in_ready(sink_in_ready),
        .out_token(sink_out_token),
        .out_valid(sink_out_valid),
        .out_ready(sink_out_ready),
        .count(sink_count)
    );

    // UART TX for result output (115200 baud at 27 MHz)
    // 27MHz / 115200 = 234.375 -> use 234
    localparam UART_DIV = 234;

    reg [7:0] uart_data;
    reg uart_start;
    wire uart_busy;
    wire uart_done;

    uart_tx #(.CLK_DIV(UART_DIV)) u_uart (
        .clk(clk),
        .rst_n(rst_n),
        .data(uart_data),
        .start(uart_start),
        .tx(uart_tx),
        .busy(uart_busy)
    );

    // State machine for dumping sink contents via UART
    localparam UART_IDLE = 3'd0;
    localparam UART_WAIT = 3'd1;
    localparam UART_SEND = 3'd2;
    localparam UART_NEXT = 3'd3;
    localparam UART_DONE = 3'd4;

    reg [2:0] uart_state;
    reg [5:0] byte_idx;  // 0-31 for each token byte
    reg [`TOKEN_WIDTH-1:0] current_token_reg;

    // Extract byte from token (big-endian)
    wire [7:0] token_byte = current_token_reg[255 - byte_idx*8 -: 8];

    assign sink_out_ready = (uart_state == UART_NEXT) && sink_out_valid;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            uart_state <= UART_IDLE;
            uart_start <= 1'b0;
            byte_idx <= 6'd0;
            current_token_reg <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            uart_start <= 1'b0;

            case (uart_state)
                UART_IDLE: begin
                    // Wait for sink to have data and ROM to be done
                    if (rom_done && sink_out_valid) begin
                        current_token_reg <= sink_out_token;
                        byte_idx <= 6'd0;
                        uart_state <= UART_SEND;
                    end
                end

                UART_SEND: begin
                    if (!uart_busy) begin
                        uart_data <= token_byte;
                        uart_start <= 1'b1;
                        uart_state <= UART_WAIT;
                    end
                end

                UART_WAIT: begin
                    if (!uart_busy && !uart_start) begin
                        if (byte_idx == 6'd31) begin
                            uart_state <= UART_NEXT;
                        end else begin
                            byte_idx <= byte_idx + 1;
                            uart_state <= UART_SEND;
                        end
                    end
                end

                UART_NEXT: begin
                    // Move to next token in sink
                    if (sink_out_valid) begin
                        current_token_reg <= sink_out_token;
                        byte_idx <= 6'd0;
                        uart_state <= UART_SEND;
                    end else begin
                        uart_state <= UART_DONE;
                    end
                end

                UART_DONE: begin
                    // Stay done
                end
            endcase
        end
    end

    // LED status
    // LED0: Running (ROM injecting)
    // LED1: ALU has all operands
    // LED2: Sink has data
    // LED3: UART transmitting
    // LED4: Done (all complete)
    // LED5: Heartbeat
    reg [23:0] heartbeat;
    always @(posedge clk) heartbeat <= heartbeat + 1;

    assign led[0] = rom_valid;
    assign led[1] = alu_out_valid;
    assign led[2] = sink_out_valid;
    assign led[3] = uart_busy;
    assign led[4] = (uart_state == UART_DONE);
    assign led[5] = heartbeat[23];

endmodule

// Simple UART transmitter
module uart_tx #(
    parameter CLK_DIV = 234  // Clock divider for baud rate
)(
    input  wire clk,
    input  wire rst_n,
    input  wire [7:0] data,
    input  wire start,
    output reg  tx,
    output wire busy
);

    reg [3:0] bit_idx;
    reg [8:0] shift_reg;  // Start bit + 8 data bits
    reg [15:0] clk_cnt;
    reg transmitting;

    assign busy = transmitting || start;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx <= 1'b1;  // Idle high
            transmitting <= 1'b0;
            bit_idx <= 4'd0;
            clk_cnt <= 16'd0;
            shift_reg <= 9'h1FF;
        end else begin
            if (start && !transmitting) begin
                transmitting <= 1'b1;
                shift_reg <= {data, 1'b0};  // Data + start bit
                bit_idx <= 4'd0;
                clk_cnt <= 16'd0;
                tx <= 1'b0;  // Start bit
            end else if (transmitting) begin
                if (clk_cnt >= CLK_DIV - 1) begin
                    clk_cnt <= 16'd0;
                    if (bit_idx >= 4'd9) begin
                        // Done - send stop bit and finish
                        tx <= 1'b1;
                        transmitting <= 1'b0;
                    end else begin
                        bit_idx <= bit_idx + 1;
                        tx <= shift_reg[bit_idx];
                    end
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end
        end
    end

endmodule
