// FLUID Add Demo Debug Testbench
// Detailed cycle-by-cycle tracing of startup and dataflow

`timescale 1ns/1ps

`include "token_defs.vh"

module tb_add_debug;

    reg clk = 0;
    wire [5:0] led;
    wire uart_tx;

    // Generate 27 MHz clock (37ns period)
    always #18.5 clk = ~clk;

    // Instantiate DUT
    top_add dut (
        .clk(clk),
        .led(led),
        .uart_tx(uart_tx)
    );

    integer cycle_count = 0;

    initial begin
        $dumpfile("tb_add_debug.vcd");
        $dumpvars(0, tb_add_debug);

        $display("=== FLUID Add Demo Debug Trace ===");
        $display("");

        // Wait for reset counter to reach near completion
        $display("Waiting for reset counter...");
        wait(dut.rst_cnt == 16'hFFF0);

        $display("");
        $display("=== Reset Transition (cycle-by-cycle) ===");
        $display("Cycle | rst_cnt | rst_n | start_st | start_pulse | ROM_st | ROM_v | ROM_r");
        $display("------+---------+-------+----------+-------------+--------+-------+------");

        // Trace 20 cycles around reset release
        repeat (30) begin
            @(posedge clk);
            cycle_count = cycle_count + 1;
            $display("%5d |  %04h   |   %b   |    %d     |      %b      |   %d    |   %b   |   %b",
                cycle_count,
                dut.rst_cnt,
                dut.rst_n,
                dut.start_state,
                dut.start_pulse,
                dut.u_rom.state,
                dut.rom_valid,
                dut.rom_ready
            );
        end

        $display("");
        $display("=== Token Injection Phase ===");
        $display("Cycle | ROM_st | idx | ROM_v | ROM_r | token_dest | token_port | token_val");
        $display("------+--------+-----+-------+-------+------------+------------+----------");

        repeat (20) begin
            @(posedge clk);
            cycle_count = cycle_count + 1;
            if (dut.rom_valid || dut.u_rom.state == 1) begin
                $display("%5d |   %d    |  %d  |   %b   |   %b   |    %04h    |     %02h     | %d",
                    cycle_count,
                    dut.u_rom.state,
                    dut.u_rom.idx,
                    dut.rom_valid,
                    dut.rom_ready,
                    `GET_DEST(dut.rom_token),
                    `GET_PORT(dut.rom_token),
                    `GET_VALUE(dut.rom_token)
                );
            end
        end

        $display("");
        $display("=== ALU State ===");
        $display("Cycle | p0_v | p0_val | p1_v | p1_val | p2_v | p2_val | fire | out_v");
        $display("------+------+--------+------+--------+------+--------+------+------");

        repeat (20) begin
            @(posedge clk);
            cycle_count = cycle_count + 1;
            $display("%5d |  %b   |   %2d   |  %b   |   %2d   |  %b   |   %2d   |  %b   |  %b",
                cycle_count,
                dut.u_alu.port0_valid, dut.u_alu.port0_value[7:0],
                dut.u_alu.port1_valid, dut.u_alu.port1_value[7:0],
                dut.u_alu.port2_valid, dut.u_alu.port2_value[7:0],
                dut.u_alu.fire,
                dut.u_alu.out_valid
            );
        end

        $display("");
        $display("=== Router Debug ===");
        $display("in0_v=%b in0_r=%b in1_v=%b in1_r=%b | alu_v=%b alu_r=%b sink_v=%b sink_r=%b",
            dut.rom_valid, dut.rom_ready,
            dut.alu_out_valid, dut.alu_out_ready,
            dut.alu_in_valid, dut.alu_in_ready,
            dut.sink_in_valid, dut.sink_in_ready
        );
        $display("select_in0=%b select_in1=%b last_select=%b",
            dut.u_router.select_in0,
            dut.u_router.select_in1,
            dut.u_router.last_select
        );
        $display("route_to_alu=%b route_to_sink=%b can_accept=%b",
            dut.u_router.route_to_alu,
            dut.u_router.route_to_sink,
            dut.u_router.can_accept
        );

        $display("");
        $display("=== Final State ===");
        $display("ROM done:       %b", dut.rom_done);
        $display("Sink count:     %d", dut.u_sink.count);
        $display("Sink out_valid: %b", dut.sink_out_valid);
        $display("Sink wr_ptr:    %d", dut.u_sink.wr_ptr);
        $display("Sink rd_ptr:    %d", dut.u_sink.rd_ptr);

        if (dut.sink_out_valid) begin
            $display("Result value:   %d (expected: 5)", `GET_VALUE(dut.sink_out_token));
        end else begin
            $display("ERROR: No result in sink!");
        end

        $display("");
        $display("LED state: %b (active-low)", led);
        $display("  LED5 (heartbeat): %s", led[5] ? "OFF" : "ON");
        $display("  LED4 (bit4):      %s", led[4] ? "OFF" : "ON");
        $display("  LED3 (bit3):      %s", led[3] ? "OFF" : "ON");
        $display("  LED2 (bit2):      %s", led[2] ? "OFF" : "ON");
        $display("  LED1 (bit1):      %s", led[1] ? "OFF" : "ON");
        $display("  LED0 (bit0):      %s", led[0] ? "OFF" : "ON");

        $finish;
    end

endmodule
