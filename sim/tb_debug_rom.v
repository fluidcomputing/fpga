`timescale 1ns/1ps
`include "token_defs.vh"

module tb_debug_rom;
    reg clk = 0;
    wire [5:0] led;

    always #18.5 clk = ~clk;

    debug_rom dut (.clk(clk), .led(led));

    initial begin
        $display("=== Debug ROM Simulation ===");

        // Wait for reset (65535 cycles)
        #2500000;

        // After reset, check for 50 cycles
        repeat(50) begin
            @(posedge clk);
            $display("t=%0t rst_n=%b start_pulse=%b rom_valid=%b rom_done=%b token_captured=%b LED=%b",
                $time, dut.rst_n, dut.start_pulse, dut.rom_valid, dut.rom_done, dut.token_captured, led);
        end

        $finish;
    end
endmodule
