// FLUID Add Demo Testbench
// Simulates the dataflow: ROM -> Router -> ALU -> Sink

`timescale 1ns/1ps

`include "token_defs.vh"

module tb_add;

    reg clk = 0;
    wire [5:0] led;
    wire uart_tx;

    // Generate 27 MHz clock (37ns period)
    always #18.5 clk = ~clk;

    // Instantiate DUT (without UART - just core dataflow)
    top_add dut (
        .clk(clk),
        .led(led),
        .uart_tx(uart_tx)
    );

    // Monitor key signals
    initial begin
        $dumpfile("tb_add.vcd");
        $dumpvars(0, tb_add);

        $display("=== FLUID Add Demo Simulation ===");
        $display("Time     | rst_n | start | ROM st | idx | ROM_v | ROM_r | ALU fire | Sink | LEDs");
        $display("---------+-------+-------+--------+-----+-------+-------+----------+------+------");

        // Wait for reset (16-bit counter = 65535 cycles @ 37ns = ~2.4ms)
        // 65535 * 37ns = 2,424,795 ns
        #2500000;

        // Monitor for 100 cycles after reset
        repeat (100) begin
            @(posedge clk);
            if (dut.rst_n) begin
                $display("%8t |   %b   |   %b   |   %d    |  %d  |   %b   |   %b   |    %b     |  %d   | %b",
                    $time,
                    dut.rst_n,
                    dut.start_pulse,
                    dut.u_rom.state,
                    dut.u_rom.idx,
                    dut.rom_valid,
                    dut.rom_ready,
                    dut.u_alu.fire,
                    dut.u_sink.count,
                    led
                );
            end
        end

        // Check final state
        $display("");
        $display("=== Final State ===");
        $display("ROM done:       %b", dut.rom_done);
        $display("Sink count:     %d", dut.u_sink.count);
        $display("Sink out_valid: %b", dut.sink_out_valid);

        if (dut.sink_out_valid) begin
            $display("Result token dest:  %h", `GET_DEST(dut.sink_out_token));
            $display("Result token port:  %h", `GET_PORT(dut.sink_out_token));
            $display("Result token value: %d (hex: %h)",
                `GET_VALUE(dut.sink_out_token),
                `GET_VALUE(dut.sink_out_token));
        end

        $display("");
        $display("ALU port0_valid: %b, value: %d", dut.u_alu.port0_valid, dut.u_alu.port0_value);
        $display("ALU port1_valid: %b, value: %d", dut.u_alu.port1_valid, dut.u_alu.port1_value);
        $display("ALU port2_valid: %b, value: %d", dut.u_alu.port2_valid, dut.u_alu.port2_value);

        $display("");
        $display("Router last_select: %b", dut.u_router.last_select);
        $display("Router select_in0:  %b", dut.u_router.select_in0);
        $display("Router select_in1:  %b", dut.u_router.select_in1);

        $finish;
    end

endmodule
