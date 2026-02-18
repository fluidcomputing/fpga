// FLUID Accumulator Test Wrapper
// Instantiates top_accum (TRUE DATAFLOW) for cocotb simulation

`include "token_defs.vh"
`include "pe_interface.vh"

module top_accum_test (
    input  wire clk,
    input  wire rst_n_ext,  // Not used - design has internal reset
    input  wire [3:0] btn_n,
    output wire [5:0] led,
    output wire uart_tx
);

    // Instantiate the TRUE DATAFLOW accumulator
    top_accum u_dut (
        .clk(clk),
        .btn_n(btn_n),
        .led(led),
        .uart_tx(uart_tx)
    );

    // Expose internal reset for test synchronization
    wire rst_n = u_dut.rst_n;

    // Debug signals for simulation visibility
    wire [63:0] dbg_register_value = u_dut.dbg_reg0;
    wire dbg_btn0_valid = u_dut.btn0_valid;
    wire dbg_btn1_valid = u_dut.btn1_valid;
    wire dbg_btn2_valid = u_dut.btn2_valid;
    wire dbg_btn3_valid = u_dut.btn3_valid;
    wire dbg_reg_in_valid = u_dut.reg_in_valid;
    wire dbg_reg_out_valid = u_dut.reg_out_valid;
    wire dbg_alu_in_valid = u_dut.alu_in_valid;
    wire dbg_alu_out_valid = u_dut.alu_out_valid;

endmodule
