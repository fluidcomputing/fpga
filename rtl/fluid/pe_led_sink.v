// FLUID LED Sink Processing Element
// Receives tokens and displays value on LEDs
// PE ID: Configurable (default 0xF100)
//
// Unlike debug sticky registers, this is a proper dataflow sink:
// - Accepts tokens via standard valid/ready handshake
// - Latches received value to LED outputs
// - Value persists until next token arrives

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_led_sink #(
    parameter [15:0] PE_ID    = 16'hF100,  // LED sink class
    parameter        NUM_LEDS = 6          // Number of LED outputs
)(
    input  wire clk,
    input  wire rst_n,

    // Token input (from router)
    `PE_INPUT_PORTS,

    // LED outputs (directly active-high, invert externally if needed)
    output reg [NUM_LEDS-1:0] led_value,

    // Debug: token count
    output reg [7:0] token_count
);

    // Accept tokens destined for us
    wire [15:0] in_dest = `GET_DEST(in_token);
    wire [63:0] in_value = `GET_VALUE(in_token);
    wire token_for_us = (in_dest == PE_ID);

    // Always ready to accept (no backpressure)
    assign in_ready = token_for_us;

    // Latch value on token arrival
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            led_value <= {NUM_LEDS{1'b0}};
            token_count <= 8'd0;
        end else if (in_valid && in_ready) begin
            // Latch lower bits of token value to LEDs
            led_value <= in_value[NUM_LEDS-1:0];
            token_count <= token_count + 1;
        end
    end

endmodule
