// FLUID FPGA Blink - Simplest possible design
// Direct clock input, no primitives

module blink (
    input  wire clk,      // 27 MHz direct
    output reg [5:0] led  // 6 LEDs
);

    reg [25:0] counter;

    always @(posedge clk) begin
        counter <= counter + 26'd1;
        led[0] <= counter[25];
        led[1] <= counter[24];
        led[2] <= counter[23];
        led[3] <= counter[22];
        led[4] <= counter[21];
        led[5] <= counter[20];
    end

endmodule
