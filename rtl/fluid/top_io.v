// FLUID Interactive I/O Demo Top Level
// Tang Primer 20K with Dock ext-board
//
// Features:
//   - Button presses generate tokens with button ID as value
//   - LED sink displays received value on LEDs
//   - UART in debug mode (sniffs all transfers) or output mode (shows values)
//   - DIP switch selects UART mode
//
// Dataflow: Button → LED Sink
//           All transfers → UART (debug mode)

`include "token_defs.vh"
`include "pe_interface.vh"

module top_io (
    input  wire clk,              // 27 MHz

    // Buttons (active-low from hardware)
    // S1=T3, S2=T2, S3=D7, S4=C7 on Tang Primer 20K Dock
    input  wire [3:0] btn_n,

    // LEDs (active-low on Tang Primer 20K)
    output wire [5:0] led,

    // UART TX
    output wire uart_tx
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

    // ========================================================================
    // PE IDs
    // ========================================================================
    localparam [15:0] LED_SINK_ID  = 16'hF100;
    localparam [15:0] UART_SINK_ID = 16'hC000;

    // ========================================================================
    // Button PE - generates tokens on button press
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] btn_token;
    wire btn_valid;
    wire btn_ready;
    wire [3:0] btn_pressed;

    pe_button #(
        .PE_ID(16'hD000),
        .OUTPUT_DEST(LED_SINK_ID),
        .OUTPUT_PORT(8'd0),
        .NUM_BUTTONS(4),
        .DEBOUNCE_MS(20),
        .CLK_FREQ_HZ(27000000)
    ) u_button (
        .clk(clk),
        .rst_n(rst_n),
        .buttons_n(btn_n),
        .out_token(btn_token),
        .out_valid(btn_valid),
        .out_ready(btn_ready),
        .dbg_pressed(btn_pressed)
    );

    // ========================================================================
    // LED Sink PE - displays value on LEDs
    // ========================================================================
    wire [5:0] led_value;
    wire [7:0] led_token_count;

    pe_led_sink #(
        .PE_ID(LED_SINK_ID),
        .NUM_LEDS(6)
    ) u_led_sink (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(btn_token),
        .in_valid(btn_valid),
        .in_ready(btn_ready),
        .led_value(led_value),
        .token_count(led_token_count)
    );

    // LEDs are directly active-low on Tang Primer 20K
    assign led = ~led_value;

    // ========================================================================
    // UART I/O - debug mode (sniffs button transfers)
    // ========================================================================
    wire uart_mode = 1'b0;  // Debug mode (sniff buses)

    pe_uart_io #(
        .PE_ID(UART_SINK_ID),
        .CLK_DIV(234)  // 27MHz / 115200 = 234
    ) u_uart_io (
        .clk(clk),
        .rst_n(rst_n),
        .mode(uart_mode),

        // OUTPUT mode: receive tokens directly
        .in_token(btn_token),
        .in_valid(btn_valid && uart_mode),
        .in_ready(),

        // DEBUG mode: sniff button output
        .dbg_token_a(btn_token),
        .dbg_valid_a(btn_valid),
        .dbg_ready_a(btn_ready),
        .dbg_label_a(8'h42),  // 'B' for Button

        // Unused debug inputs
        .dbg_token_b({`TOKEN_WIDTH{1'b0}}),
        .dbg_valid_b(1'b0),
        .dbg_ready_b(1'b0),
        .dbg_label_b(8'h00),

        .dbg_token_c({`TOKEN_WIDTH{1'b0}}),
        .dbg_valid_c(1'b0),
        .dbg_ready_c(1'b0),
        .dbg_label_c(8'h00),

        .dbg_token_d({`TOKEN_WIDTH{1'b0}}),
        .dbg_valid_d(1'b0),
        .dbg_ready_d(1'b0),
        .dbg_label_d(8'h00),

        .uart_tx(uart_tx),
        .busy()
    );

endmodule
