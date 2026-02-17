// FLUID FPGA Blink - Simplest possible design
// Direct clock input, no primitives
// LEDs are active-low (accent 0 = ON)

module blink (
    input  wire clk,      // 27 MHz direct
    output reg [5:0] led  // 6 LEDs (active-low)
);

    reg [27:0] counter;   // Larger counter for slower blink

    always @(posedge clk) begin
        counter <= counter + 28'd1;
        // Invert for active-low LEDs, use higher bits for slower
        led[0] <= ~counter[27];  // ~1 Hz
        led[1] <= ~counter[26];  // ~2 Hz
        led[2] <= ~counter[25];  // ~4 Hz
        led[3] <= ~counter[24];  // ~8 Hz
        led[4] <= ~counter[23];  // ~16 Hz
        led[5] <= ~counter[22];  // ~32 Hz
    end

endmodule
