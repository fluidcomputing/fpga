// FLUID I/O Test Top Module
// Tests pe_led_sink, pe_button, pe_uart_io
//
// Test setup:
//   ROM → LED Sink (displays value)
//   Button → Counter → LED Sink (count button presses)

`include "token_defs.vh"
`include "pe_interface.vh"

module top_io_test (
    input  wire clk,

    // Buttons (directly active-low from hardware)
    input  wire [4:0] buttons_n,

    // LEDs
    output wire [5:0] led,

    // UART
    output wire uart_tx,

    // Mode switch for UART (directly active-low, directly from hardware)
    input  wire mode_switch_n
);

    // ========================================================================
    // Reset Generation
    // ========================================================================
    reg [15:0] rst_cnt = 16'd0;
    wire rst_n = (rst_cnt == 16'hFFFF);

    always @(posedge clk) begin
        if (!rst_n)
            rst_cnt <= rst_cnt + 1;
    end

    // Start pulse
    reg rst_n_d;
    wire start_pulse = rst_n && !rst_n_d;
    always @(posedge clk) rst_n_d <= rst_n;

    // ========================================================================
    // Test Token Generator (simple ROM with test values)
    // ========================================================================
    localparam [15:0] LED_SINK_ID = 16'hF100;

    // ROM state machine
    localparam ROM_IDLE = 2'd0;
    localparam ROM_SEND = 2'd1;
    localparam ROM_WAIT = 2'd2;
    localparam ROM_DONE = 2'd3;

    reg [1:0] rom_state;
    reg [2:0] rom_idx;
    reg [`TOKEN_WIDTH-1:0] rom_token;
    reg rom_valid;
    wire rom_ready;

    // Token values to send
    wire [63:0] rom_values [0:2];
    assign rom_values[0] = 64'd1;
    assign rom_values[1] = 64'd7;   // 0b000111 on LEDs
    assign rom_values[2] = 64'd42;  // 0b101010 on LEDs

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rom_state <= ROM_IDLE;
            rom_idx <= 3'd0;
            rom_valid <= 1'b0;
            rom_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            case (rom_state)
                ROM_IDLE: begin
                    if (start_pulse) begin
                        rom_state <= ROM_SEND;
                        rom_idx <= 3'd0;
                    end
                end

                ROM_SEND: begin
                    // Build token
                    rom_token <= {`TOKEN_WIDTH{1'b0}};
                    rom_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= LED_SINK_ID;
                    rom_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= 8'd0;
                    rom_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                    rom_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= rom_values[rom_idx];
                    rom_valid <= 1'b1;
                    rom_state <= ROM_WAIT;
                end

                ROM_WAIT: begin
                    if (rom_valid && rom_ready) begin
                        rom_valid <= 1'b0;
                        if (rom_idx == 2) begin
                            rom_state <= ROM_DONE;
                        end else begin
                            rom_idx <= rom_idx + 1;
                            rom_state <= ROM_SEND;
                        end
                    end
                end

                ROM_DONE: begin
                    rom_valid <= 1'b0;
                    // Stay here
                end
            endcase
        end
    end

    // ========================================================================
    // Button PE
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] btn_token;
    wire btn_valid;
    wire btn_ready;
    wire [4:0] btn_pressed;

    pe_button #(
        .PE_ID(16'hD000),
        .OUTPUT_DEST(LED_SINK_ID),
        .OUTPUT_PORT(8'd0),
        .NUM_BUTTONS(5),
        .DEBOUNCE_MS(20),
        .CLK_FREQ_HZ(27000000)
    ) u_button (
        .clk(clk),
        .rst_n(rst_n),
        .buttons_n(buttons_n),
        .out_token(btn_token),
        .out_valid(btn_valid),
        .out_ready(btn_ready),
        .dbg_pressed(btn_pressed)
    );

    // ========================================================================
    // Simple Router/Mux (ROM or Button → LED Sink)
    // ========================================================================
    // Priority: ROM first, then button
    wire [`TOKEN_WIDTH-1:0] mux_token = rom_valid ? rom_token : btn_token;
    wire mux_valid = rom_valid || btn_valid;
    wire mux_ready;

    assign rom_ready = mux_ready;
    assign btn_ready = !rom_valid && mux_ready;

    // ========================================================================
    // LED Sink PE
    // ========================================================================
    wire [5:0] led_value;
    wire [7:0] led_token_count;

    pe_led_sink #(
        .PE_ID(LED_SINK_ID),
        .NUM_LEDS(6)
    ) u_led_sink (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(mux_token),
        .in_valid(mux_valid),
        .in_ready(mux_ready),
        .led_value(led_value),
        .token_count(led_token_count)
    );

    // LEDs active-low on Tang Primer 20K
    assign led = ~led_value;

    // ========================================================================
    // UART I/O (switchable debug/output mode)
    // ========================================================================
    wire uart_mode = ~mode_switch_n;  // Active-high internal

    pe_uart_io #(
        .PE_ID(16'hC000),
        .CLK_DIV(234)  // 27MHz / 115200
    ) u_uart_io (
        .clk(clk),
        .rst_n(rst_n),
        .mode(uart_mode),

        // OUTPUT mode input
        .in_token(mux_token),
        .in_valid(mux_valid && uart_mode),
        .in_ready(),  // Not used in this test

        // DEBUG mode sniff inputs
        .dbg_token_a(rom_token),
        .dbg_valid_a(rom_valid),
        .dbg_ready_a(rom_ready),
        .dbg_label_a(8'h52),  // 'R'

        .dbg_token_b(btn_token),
        .dbg_valid_b(btn_valid),
        .dbg_ready_b(btn_ready),
        .dbg_label_b(8'h42),  // 'B'

        .dbg_token_c(mux_token),
        .dbg_valid_c(mux_valid && mux_ready),
        .dbg_ready_c(1'b1),
        .dbg_label_c(8'h4C),  // 'L' (to LED)

        .dbg_token_d({`TOKEN_WIDTH{1'b0}}),
        .dbg_valid_d(1'b0),
        .dbg_ready_d(1'b0),
        .dbg_label_d(8'h00),

        .uart_tx(uart_tx),
        .busy()
    );

    // ========================================================================
    // Debug outputs for simulation
    // ========================================================================
    // Directly accessible signals for cocotb
    wire [5:0] dbg_led_value = led_value;
    wire [7:0] dbg_token_count = led_token_count;
    wire [4:0] dbg_btn_pressed = btn_pressed;
    wire       dbg_rom_valid = rom_valid;
    wire       dbg_btn_valid = btn_valid;
    wire       dbg_mux_valid = mux_valid;
    wire       dbg_mux_ready = mux_ready;

endmodule
