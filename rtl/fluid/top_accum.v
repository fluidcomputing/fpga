// FLUID Accumulator Demo - TRUE DATAFLOW
// Tang Primer 20K with Dock ext-board
//
// Button 0 (S1): CLEAR - reset to 0
// Button 1 (S2): ADD 1
// Button 2 (S3): ADD 2
// Button 3 (S4): ADD 3
//
// ARCHITECTURE (pure dataflow, no centralized scheduler):
//   - No system_busy gating
//   - No merged_* signals or priority muxes
//   - Direct button -> fork -> const paths
//   - router_multi for register/ALU inputs (round-robin arbitration)
//   - Simple 2-to-1 LED mux as output glue (not a scheduler)
//
// Coordination via:
//   - PE firing rules (ALU waits for all 3 ports)
//   - Round-robin routers (no priority, no serialization)
//   - Backpressure propagation (ready signals)
//
// SEMANTIC SAFETY NOTE:
//   pe_port_collector matches tokens by port only, not seq_id.
//   Overlapping button presses can interleave tokens incorrectly.
//   Works correctly when presses are human-spaced (~20ms debounce).
//   See DEVLOG.md for overlap-safe alternatives.

`include "token_defs.vh"
`include "pe_interface.vh"

module top_accum (
    input  wire clk,
    input  wire [3:0] btn_n,
    output wire [5:0] led,
    output wire uart_tx
);

    // Reset
    reg [15:0] rst_cnt = 16'd0;
    wire rst_n = (rst_cnt == 16'hFFFF);
    always @(posedge clk) if (!rst_n) rst_cnt <= rst_cnt + 1;

    // Heartbeat
    reg [25:0] heartbeat;
    always @(posedge clk) heartbeat <= heartbeat + 1;

    // PE IDs
    localparam [15:0] REGISTER_ID = 16'h4000;
    localparam [15:0] ALU_ID      = 16'h1000;
    localparam [15:0] LED_SINK_ID = 16'hF100;
    localparam [15:0] FORK_WR_ID  = 16'h6001;

    // ========================================================================
    // BUTTON 0: CLEAR (single-token WRITE)
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] btn0_token;
    wire btn0_valid, btn0_ready;

    pe_button_single #(.PE_ID(16'hD000), .OUT_DEST(16'h6010), .OUT_PORT(8'd0),
        .DEBOUNCE_MS(20), .CLK_FREQ_HZ(27000000)
    ) u_btn0 (.clk(clk), .rst_n(rst_n), .button_n(btn_n[0]),
        .out_token(btn0_token), .out_valid(btn0_valid), .out_ready(btn0_ready), .dbg_pressed());

    wire [`TOKEN_WIDTH-1:0] fork0_out0, fork0_out1, fork0_out2, fork0_out3;
    wire fork0_v0, fork0_v1, fork0_v2, fork0_v3;
    wire fork0_r0, fork0_r1, fork0_r2, fork0_r3;

    pe_fork #(.PE_ID(16'h6010), .NUM_OUTPUTS(2),
        .OUT0_DEST(16'h6110), .OUT0_PORT(8'd0),
        .OUT1_DEST(16'h6111), .OUT1_PORT(8'd0),
        .OUT2_DEST(16'hFFFF), .OUT2_PORT(8'd0),
        .OUT3_DEST(16'hFFFF), .OUT3_PORT(8'd0)
    ) u_fork0 (.clk(clk), .rst_n(rst_n),
        .in_token(btn0_token), .in_valid(btn0_valid), .in_ready(btn0_ready),
        .out_token_0(fork0_out0), .out_valid_0(fork0_v0), .out_ready_0(fork0_r0),
        .out_token_1(fork0_out1), .out_valid_1(fork0_v1), .out_ready_1(fork0_r1),
        .out_token_2(fork0_out2), .out_valid_2(fork0_v2), .out_ready_2(fork0_r2),
        .out_token_3(fork0_out3), .out_valid_3(fork0_v3), .out_ready_3(fork0_r3),
        .dbg_busy());

    // CLEAR: flags=0x01 (WRITE), seq_id=0, value=0
    wire [`TOKEN_WIDTH-1:0] clr_tok;
    wire clr_v, clr_r;

    pe_const #(.PE_ID(16'h6110), .OUT_DEST(REGISTER_ID), .OUT_PORT(8'd0),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h01), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd0)
    ) u_clr (.clk(clk), .rst_n(rst_n),
        .in_token(fork0_out0), .in_valid(fork0_v0), .in_ready(fork0_r0),
        .out_token(clr_tok), .out_valid(clr_v), .out_ready(clr_r), .dbg_triggered());

    // LED for CLEAR
    wire [`TOKEN_WIDTH-1:0] clr_led_tok;
    wire clr_led_v, clr_led_r;

    pe_const #(.PE_ID(16'h6111), .OUT_DEST(LED_SINK_ID), .OUT_PORT(8'd0),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd0)
    ) u_clr_led (.clk(clk), .rst_n(rst_n),
        .in_token(fork0_out1), .in_valid(fork0_v1), .in_ready(fork0_r1),
        .out_token(clr_led_tok), .out_valid(clr_led_v), .out_ready(clr_led_r), .dbg_triggered());

    // ========================================================================
    // BUTTON 1: ADD 1
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] btn1_token;
    wire btn1_valid, btn1_ready;

    pe_button_single #(.PE_ID(16'hD001), .OUT_DEST(16'h6020), .OUT_PORT(8'd0),
        .DEBOUNCE_MS(20), .CLK_FREQ_HZ(27000000)
    ) u_btn1 (.clk(clk), .rst_n(rst_n), .button_n(btn_n[1]),
        .out_token(btn1_token), .out_valid(btn1_valid), .out_ready(btn1_ready), .dbg_pressed());

    wire [`TOKEN_WIDTH-1:0] fork1_out0, fork1_out1, fork1_out2, fork1_out3;
    wire fork1_v0, fork1_v1, fork1_v2, fork1_v3;
    wire fork1_r0, fork1_r1, fork1_r2, fork1_r3;

    pe_fork #(.PE_ID(16'h6020), .NUM_OUTPUTS(3),
        .OUT0_DEST(16'h6120), .OUT0_PORT(8'd0),
        .OUT1_DEST(16'h6121), .OUT1_PORT(8'd0),
        .OUT2_DEST(16'h6122), .OUT2_PORT(8'd0),
        .OUT3_DEST(16'hFFFF), .OUT3_PORT(8'd0)
    ) u_fork1 (.clk(clk), .rst_n(rst_n),
        .in_token(btn1_token), .in_valid(btn1_valid), .in_ready(btn1_ready),
        .out_token_0(fork1_out0), .out_valid_0(fork1_v0), .out_ready_0(fork1_r0),
        .out_token_1(fork1_out1), .out_valid_1(fork1_v1), .out_ready_1(fork1_r1),
        .out_token_2(fork1_out2), .out_valid_2(fork1_v2), .out_ready_2(fork1_r2),
        .out_token_3(fork1_out3), .out_valid_3(fork1_v3), .out_ready_3(fork1_r3),
        .dbg_busy());

    wire [`TOKEN_WIDTH-1:0] add1_read_tok, add1_val_tok, add1_op_tok;
    wire add1_read_v, add1_val_v, add1_op_v, add1_read_r, add1_val_r, add1_op_r;

    pe_const #(.PE_ID(16'h6120), .OUT_DEST(REGISTER_ID), .OUT_PORT(8'd0),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd0)
    ) u_add1_read (.clk(clk), .rst_n(rst_n),
        .in_token(fork1_out0), .in_valid(fork1_v0), .in_ready(fork1_r0),
        .out_token(add1_read_tok), .out_valid(add1_read_v), .out_ready(add1_read_r), .dbg_triggered());

    pe_const #(.PE_ID(16'h6121), .OUT_DEST(ALU_ID), .OUT_PORT(8'd1),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd1)
    ) u_add1_val (.clk(clk), .rst_n(rst_n),
        .in_token(fork1_out1), .in_valid(fork1_v1), .in_ready(fork1_r1),
        .out_token(add1_val_tok), .out_valid(add1_val_v), .out_ready(add1_val_r), .dbg_triggered());

    pe_const #(.PE_ID(16'h6122), .OUT_DEST(ALU_ID), .OUT_PORT(8'd2),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd0)
    ) u_add1_op (.clk(clk), .rst_n(rst_n),
        .in_token(fork1_out2), .in_valid(fork1_v2), .in_ready(fork1_r2),
        .out_token(add1_op_tok), .out_valid(add1_op_v), .out_ready(add1_op_r), .dbg_triggered());

    // ========================================================================
    // BUTTON 2: ADD 2
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] btn2_token;
    wire btn2_valid, btn2_ready;

    pe_button_single #(.PE_ID(16'hD002), .OUT_DEST(16'h6030), .OUT_PORT(8'd0),
        .DEBOUNCE_MS(20), .CLK_FREQ_HZ(27000000)
    ) u_btn2 (.clk(clk), .rst_n(rst_n), .button_n(btn_n[2]),
        .out_token(btn2_token), .out_valid(btn2_valid), .out_ready(btn2_ready), .dbg_pressed());

    wire [`TOKEN_WIDTH-1:0] fork2_out0, fork2_out1, fork2_out2, fork2_out3;
    wire fork2_v0, fork2_v1, fork2_v2, fork2_v3;
    wire fork2_r0, fork2_r1, fork2_r2, fork2_r3;

    pe_fork #(.PE_ID(16'h6030), .NUM_OUTPUTS(3),
        .OUT0_DEST(16'h6130), .OUT0_PORT(8'd0),
        .OUT1_DEST(16'h6131), .OUT1_PORT(8'd0),
        .OUT2_DEST(16'h6132), .OUT2_PORT(8'd0),
        .OUT3_DEST(16'hFFFF), .OUT3_PORT(8'd0)
    ) u_fork2 (.clk(clk), .rst_n(rst_n),
        .in_token(btn2_token), .in_valid(btn2_valid), .in_ready(btn2_ready),
        .out_token_0(fork2_out0), .out_valid_0(fork2_v0), .out_ready_0(fork2_r0),
        .out_token_1(fork2_out1), .out_valid_1(fork2_v1), .out_ready_1(fork2_r1),
        .out_token_2(fork2_out2), .out_valid_2(fork2_v2), .out_ready_2(fork2_r2),
        .out_token_3(fork2_out3), .out_valid_3(fork2_v3), .out_ready_3(fork2_r3),
        .dbg_busy());

    wire [`TOKEN_WIDTH-1:0] add2_read_tok, add2_val_tok, add2_op_tok;
    wire add2_read_v, add2_val_v, add2_op_v, add2_read_r, add2_val_r, add2_op_r;

    pe_const #(.PE_ID(16'h6130), .OUT_DEST(REGISTER_ID), .OUT_PORT(8'd0),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd0)
    ) u_add2_read (.clk(clk), .rst_n(rst_n),
        .in_token(fork2_out0), .in_valid(fork2_v0), .in_ready(fork2_r0),
        .out_token(add2_read_tok), .out_valid(add2_read_v), .out_ready(add2_read_r), .dbg_triggered());

    pe_const #(.PE_ID(16'h6131), .OUT_DEST(ALU_ID), .OUT_PORT(8'd1),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd2)
    ) u_add2_val (.clk(clk), .rst_n(rst_n),
        .in_token(fork2_out1), .in_valid(fork2_v1), .in_ready(fork2_r1),
        .out_token(add2_val_tok), .out_valid(add2_val_v), .out_ready(add2_val_r), .dbg_triggered());

    pe_const #(.PE_ID(16'h6132), .OUT_DEST(ALU_ID), .OUT_PORT(8'd2),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd0)
    ) u_add2_op (.clk(clk), .rst_n(rst_n),
        .in_token(fork2_out2), .in_valid(fork2_v2), .in_ready(fork2_r2),
        .out_token(add2_op_tok), .out_valid(add2_op_v), .out_ready(add2_op_r), .dbg_triggered());

    // ========================================================================
    // BUTTON 3: ADD 3
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] btn3_token;
    wire btn3_valid, btn3_ready;

    pe_button_single #(.PE_ID(16'hD003), .OUT_DEST(16'h6040), .OUT_PORT(8'd0),
        .DEBOUNCE_MS(20), .CLK_FREQ_HZ(27000000)
    ) u_btn3 (.clk(clk), .rst_n(rst_n), .button_n(btn_n[3]),
        .out_token(btn3_token), .out_valid(btn3_valid), .out_ready(btn3_ready), .dbg_pressed());

    wire [`TOKEN_WIDTH-1:0] fork3_out0, fork3_out1, fork3_out2, fork3_out3;
    wire fork3_v0, fork3_v1, fork3_v2, fork3_v3;
    wire fork3_r0, fork3_r1, fork3_r2, fork3_r3;

    pe_fork #(.PE_ID(16'h6040), .NUM_OUTPUTS(3),
        .OUT0_DEST(16'h6140), .OUT0_PORT(8'd0),
        .OUT1_DEST(16'h6141), .OUT1_PORT(8'd0),
        .OUT2_DEST(16'h6142), .OUT2_PORT(8'd0),
        .OUT3_DEST(16'hFFFF), .OUT3_PORT(8'd0)
    ) u_fork3 (.clk(clk), .rst_n(rst_n),
        .in_token(btn3_token), .in_valid(btn3_valid), .in_ready(btn3_ready),
        .out_token_0(fork3_out0), .out_valid_0(fork3_v0), .out_ready_0(fork3_r0),
        .out_token_1(fork3_out1), .out_valid_1(fork3_v1), .out_ready_1(fork3_r1),
        .out_token_2(fork3_out2), .out_valid_2(fork3_v2), .out_ready_2(fork3_r2),
        .out_token_3(fork3_out3), .out_valid_3(fork3_v3), .out_ready_3(fork3_r3),
        .dbg_busy());

    wire [`TOKEN_WIDTH-1:0] add3_read_tok, add3_val_tok, add3_op_tok;
    wire add3_read_v, add3_val_v, add3_op_v, add3_read_r, add3_val_r, add3_op_r;

    pe_const #(.PE_ID(16'h6140), .OUT_DEST(REGISTER_ID), .OUT_PORT(8'd0),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd0)
    ) u_add3_read (.clk(clk), .rst_n(rst_n),
        .in_token(fork3_out0), .in_valid(fork3_v0), .in_ready(fork3_r0),
        .out_token(add3_read_tok), .out_valid(add3_read_v), .out_ready(add3_read_r), .dbg_triggered());

    pe_const #(.PE_ID(16'h6141), .OUT_DEST(ALU_ID), .OUT_PORT(8'd1),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd3)
    ) u_add3_val (.clk(clk), .rst_n(rst_n),
        .in_token(fork3_out1), .in_valid(fork3_v1), .in_ready(fork3_r1),
        .out_token(add3_val_tok), .out_valid(add3_val_v), .out_ready(add3_val_r), .dbg_triggered());

    pe_const #(.PE_ID(16'h6142), .OUT_DEST(ALU_ID), .OUT_PORT(8'd2),
        .OUT_TYPE(`TTYPE_UINT64), .OUT_FLAGS(8'h00), .OUT_SEQ_ID(16'd0), .OUT_VALUE(64'd0)
    ) u_add3_op (.clk(clk), .rst_n(rst_n),
        .in_token(fork3_out2), .in_valid(fork3_v2), .in_ready(fork3_r2),
        .out_token(add3_op_tok), .out_valid(add3_op_v), .out_ready(add3_op_r), .dbg_triggered());

    // ========================================================================
    // REGISTER PE
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] reg_in_token;
    wire reg_in_valid, reg_in_ready;
    wire [`TOKEN_WIDTH-1:0] reg_out_token;
    wire reg_out_valid, reg_out_ready;
    wire [63:0] dbg_reg0;

    pe_register #(
        .PE_ID(REGISTER_ID), .NUM_REGS(1),
        .OUTPUT_DEST(ALU_ID), .OUTPUT_PORT(8'd0), .EMIT_ON_WRITE(0)
    ) u_register (
        .clk(clk), .rst_n(rst_n),
        .in_token(reg_in_token), .in_valid(reg_in_valid), .in_ready(reg_in_ready),
        .out_token(reg_out_token), .out_valid(reg_out_valid), .out_ready(reg_out_ready),
        .dbg_busy(), .dbg_reg0(dbg_reg0));

    // ========================================================================
    // ALU PE
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] alu_in_token;
    wire alu_in_valid, alu_in_ready;
    wire [`TOKEN_WIDTH-1:0] alu_out_token;
    wire alu_out_valid, alu_out_ready;

    pe_alu #(
        .PE_ID(ALU_ID), .OUTPUT_DEST(FORK_WR_ID), .OUTPUT_PORT(8'd0)
    ) u_alu (
        .clk(clk), .rst_n(rst_n),
        .in_token(alu_in_token), .in_valid(alu_in_valid), .in_ready(alu_in_ready),
        .out_token(alu_out_token), .out_valid(alu_out_valid), .out_ready(alu_out_ready),
        .dbg_port0_valid(), .dbg_port1_valid(), .dbg_port2_valid(), .dbg_fire());

    // ========================================================================
    // FORK: ALU output → WRITE + LED
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] fork_wr_out0, fork_wr_out1, fork_wr_out2, fork_wr_out3;
    wire fork_wr_v0, fork_wr_v1, fork_wr_v2, fork_wr_v3;
    wire fork_wr_r0, fork_wr_r1, fork_wr_r2, fork_wr_r3;

    pe_fork #(.PE_ID(FORK_WR_ID), .NUM_OUTPUTS(2),
        .OUT0_DEST(16'h6200), .OUT0_PORT(8'd0),  // To flag_set for WRITE
        .OUT1_DEST(LED_SINK_ID), .OUT1_PORT(8'd0),
        .OUT2_DEST(16'hFFFF), .OUT2_PORT(8'd0),
        .OUT3_DEST(16'hFFFF), .OUT3_PORT(8'd0)
    ) u_fork_wr (
        .clk(clk), .rst_n(rst_n),
        .in_token(alu_out_token), .in_valid(alu_out_valid), .in_ready(alu_out_ready),
        .out_token_0(fork_wr_out0), .out_valid_0(fork_wr_v0), .out_ready_0(fork_wr_r0),
        .out_token_1(fork_wr_out1), .out_valid_1(fork_wr_v1), .out_ready_1(fork_wr_r1),
        .out_token_2(fork_wr_out2), .out_valid_2(fork_wr_v2), .out_ready_2(fork_wr_r2),
        .out_token_3(fork_wr_out3), .out_valid_3(fork_wr_v3), .out_ready_3(fork_wr_r3),
        .dbg_busy());

    // Convert ALU output to single-token WRITE (flags=0x01)
    wire [`TOKEN_WIDTH-1:0] write_tok;
    wire write_v, write_r;

    pe_flag_set #(.PE_ID(16'h6200), .OUT_DEST(REGISTER_ID), .OUT_PORT(8'd0),
        .OUT_FLAGS(8'h01)  // WRITE flag for single-token mode
    ) u_flag_set (.clk(clk), .rst_n(rst_n),
        .in_token(fork_wr_out0), .in_valid(fork_wr_v0), .in_ready(fork_wr_r0),
        .out_token(write_tok), .out_valid(write_v), .out_ready(write_r));

    // ========================================================================
    // LED SINK (simple mux - acceptable output glue)
    // ========================================================================
    wire [5:0] led_value;
    wire [`TOKEN_WIDTH-1:0] led_in_tok;
    wire led_in_v, led_in_r;

    wire sel_clr_led = clr_led_v;
    assign led_in_tok = sel_clr_led ? clr_led_tok : fork_wr_out1;
    assign led_in_v = clr_led_v || fork_wr_v1;
    assign clr_led_r = led_in_r && sel_clr_led;
    assign fork_wr_r1 = led_in_r && !sel_clr_led;

    pe_led_sink #(.PE_ID(LED_SINK_ID), .NUM_LEDS(6)
    ) u_led_sink (.clk(clk), .rst_n(rst_n),
        .in_token(led_in_tok), .in_valid(led_in_v), .in_ready(led_in_r),
        .led_value(led_value));

    // ========================================================================
    // ROUTER: Register inputs (round-robin, no priority)
    // ========================================================================
    router_multi #(
        .DEST0_ID(REGISTER_ID), .DEST1_ID(16'hFFFF),
        .DEST2_ID(16'hFFFF), .DEST3_ID(16'hFFFF)
    ) u_router_reg (
        .clk(clk), .rst_n(rst_n),
        .in0_token(clr_tok),        .in0_valid(clr_v),        .in0_ready(clr_r),
        .in1_token(add1_read_tok),  .in1_valid(add1_read_v),  .in1_ready(add1_read_r),
        .in2_token(add2_read_tok),  .in2_valid(add2_read_v),  .in2_ready(add2_read_r),
        .in3_token(add3_read_tok),  .in3_valid(add3_read_v),  .in3_ready(add3_read_r),
        .in4_token(write_tok),      .in4_valid(write_v),      .in4_ready(write_r),
        .in5_token({`TOKEN_WIDTH{1'b0}}), .in5_valid(1'b0),   .in5_ready(),
        .in6_token({`TOKEN_WIDTH{1'b0}}), .in6_valid(1'b0),   .in6_ready(),
        .in7_token({`TOKEN_WIDTH{1'b0}}), .in7_valid(1'b0),   .in7_ready(),
        .out0_token(reg_in_token),  .out0_valid(reg_in_valid), .out0_ready(reg_in_ready),
        .out1_token(), .out1_valid(), .out1_ready(1'b1),
        .out2_token(), .out2_valid(), .out2_ready(1'b1),
        .out3_token(), .out3_valid(), .out3_ready(1'b1));

    // ========================================================================
    // ROUTER: ALU inputs (round-robin, no priority)
    // ========================================================================
    router_multi #(
        .DEST0_ID(ALU_ID), .DEST1_ID(16'hFFFF),
        .DEST2_ID(16'hFFFF), .DEST3_ID(16'hFFFF)
    ) u_router_alu (
        .clk(clk), .rst_n(rst_n),
        .in0_token(reg_out_token),  .in0_valid(reg_out_valid), .in0_ready(reg_out_ready),
        .in1_token(add1_val_tok),   .in1_valid(add1_val_v),    .in1_ready(add1_val_r),
        .in2_token(add2_val_tok),   .in2_valid(add2_val_v),    .in2_ready(add2_val_r),
        .in3_token(add3_val_tok),   .in3_valid(add3_val_v),    .in3_ready(add3_val_r),
        .in4_token(add1_op_tok),    .in4_valid(add1_op_v),     .in4_ready(add1_op_r),
        .in5_token(add2_op_tok),    .in5_valid(add2_op_v),     .in5_ready(add2_op_r),
        .in6_token(add3_op_tok),    .in6_valid(add3_op_v),     .in6_ready(add3_op_r),
        .in7_token({`TOKEN_WIDTH{1'b0}}), .in7_valid(1'b0),    .in7_ready(),
        .out0_token(alu_in_token),  .out0_valid(alu_in_valid), .out0_ready(alu_in_ready),
        .out1_token(), .out1_valid(), .out1_ready(1'b1),
        .out2_token(), .out2_valid(), .out2_ready(1'b1),
        .out3_token(), .out3_valid(), .out3_ready(1'b1));

    // ========================================================================
    // LED Output
    // ========================================================================
    assign led[5] = ~heartbeat[25];
    assign led[4:0] = ~led_value[4:0];

    // ========================================================================
    // UART Debug
    // ========================================================================
    pe_uart_io #(.PE_ID(16'hC000), .CLK_DIV(234)
    ) u_uart (.clk(clk), .rst_n(rst_n), .mode(1'b0),
        .in_token({`TOKEN_WIDTH{1'b0}}), .in_valid(1'b0), .in_ready(),
        .dbg_token_a(reg_in_token), .dbg_valid_a(reg_in_valid && reg_in_ready),
        .dbg_ready_a(1'b1), .dbg_label_a(8'h52),
        .dbg_token_b(alu_in_token), .dbg_valid_b(alu_in_valid && alu_in_ready),
        .dbg_ready_b(1'b1), .dbg_label_b(8'h41),
        .dbg_token_c(alu_out_token), .dbg_valid_c(alu_out_valid && alu_out_ready),
        .dbg_ready_c(1'b1), .dbg_label_c(8'h4F),
        .dbg_token_d(reg_out_token), .dbg_valid_d(reg_out_valid && reg_out_ready),
        .dbg_ready_d(1'b1), .dbg_label_d(8'h56),
        .uart_tx(uart_tx), .busy());

endmodule
