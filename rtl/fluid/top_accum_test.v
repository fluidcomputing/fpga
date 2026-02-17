// FLUID Accumulator Test Top Module
// For cocotb simulation

`include "token_defs.vh"
`include "pe_interface.vh"

module top_accum_test (
    input  wire clk,
    input  wire rst_n_ext,

    // Buttons (active-low)
    input  wire [3:0] btn_n,

    // LEDs
    output wire [5:0] led,

    // UART TX
    output wire uart_tx
);

    // ========================================================================
    // Reset Generation
    // ========================================================================
    reg [15:0] rst_cnt = 16'd0;
    wire rst_n_internal = (rst_cnt == 16'hFFFF);
    wire rst_n = rst_n_ext && rst_n_internal;

    always @(posedge clk) begin
        if (!rst_n_internal)
            rst_cnt <= rst_cnt + 1;
    end

    // ========================================================================
    // PE IDs
    // ========================================================================
    localparam [15:0] REGISTER_ID = 16'h4000;

    // ========================================================================
    // Button PE
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] btn_token;
    wire btn_valid;
    wire btn_ready;
    wire [3:0] btn_pressed;

    pe_button #(
        .PE_ID(16'hD000),
        .OUTPUT_DEST(16'h0000),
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
    // Accumulator State Machine
    // ========================================================================
    localparam ST_IDLE  = 3'd0;
    localparam ST_BRANCH = 3'd1;
    localparam ST_CLEAR = 3'd2;
    localparam ST_READ  = 3'd3;
    localparam ST_ADD   = 3'd4;
    localparam ST_WRITE = 3'd5;
    localparam ST_DISPLAY = 3'd6;

    reg [2:0] state;
    reg [63:0] btn_value;
    reg [63:0] current_value;
    reg [63:0] new_value;
    reg [`TOKEN_WIDTH-1:0] gen_token;
    reg gen_valid;

    assign btn_ready = (state == ST_IDLE);

    // ========================================================================
    // Register PE
    // ========================================================================
    wire reg_in_ready;
    wire [`TOKEN_WIDTH-1:0] reg_out_token;
    wire reg_out_valid;
    wire [63:0] dbg_reg0;

    pe_register #(
        .PE_ID(REGISTER_ID),
        .NUM_REGS(1),
        .OUTPUT_DEST(16'h0000),
        .OUTPUT_PORT(8'd0),
        .EMIT_ON_WRITE(1)
    ) u_register (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(gen_token),
        .in_valid(gen_valid && (state == ST_READ || state == ST_WRITE || state == ST_CLEAR)),
        .in_ready(reg_in_ready),
        .out_token(reg_out_token),
        .out_valid(reg_out_valid),
        .out_ready(1'b1),
        .dbg_busy(),
        .dbg_reg0(dbg_reg0)
    );

    // ========================================================================
    // State Machine
    // ========================================================================
    wire [63:0] btn_token_value = `GET_VALUE(btn_token);
    wire [63:0] reg_out_value = `GET_VALUE(reg_out_token);

    wire [63:0] add_amount = (btn_value == 64'd0) ? 64'd0 :
                             (btn_value == 64'd1) ? 64'd1 :
                             (btn_value == 64'd2) ? 64'd2 :
                             (btn_value == 64'd3) ? 64'd4 : 64'd0;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= ST_IDLE;
            btn_value <= 64'd0;
            current_value <= 64'd0;
            new_value <= 64'd0;
            gen_valid <= 1'b0;
            gen_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            case (state)
                ST_IDLE: begin
                    gen_valid <= 1'b0;
                    if (btn_valid && btn_ready) begin
                        btn_value <= btn_token_value;
                        state <= ST_BRANCH;
                    end
                end

                ST_BRANCH: begin
                    if (btn_value == 64'd0) begin
                        state <= ST_CLEAR;
                    end else begin
                        state <= ST_READ;
                    end
                end

                ST_CLEAR: begin
                    gen_token <= {`TOKEN_WIDTH{1'b0}};
                    gen_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= REGISTER_ID;
                    gen_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= 8'd0;
                    gen_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                    gen_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'h01;
                    gen_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= 16'd0;
                    gen_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= 64'd0;
                    gen_valid <= 1'b1;
                    if (gen_valid && reg_in_ready) begin
                        gen_valid <= 1'b0;
                        state <= ST_DISPLAY;
                    end
                end

                ST_READ: begin
                    gen_token <= {`TOKEN_WIDTH{1'b0}};
                    gen_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= REGISTER_ID;
                    gen_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= 8'd0;
                    gen_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                    gen_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'h00;
                    gen_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= 16'd0;
                    gen_valid <= 1'b1;
                    if (gen_valid && reg_in_ready) begin
                        gen_valid <= 1'b0;
                        state <= ST_ADD;
                    end
                end

                ST_ADD: begin
                    if (reg_out_valid) begin
                        current_value <= reg_out_value;
                        new_value <= reg_out_value + add_amount;
                        state <= ST_WRITE;
                    end
                end

                ST_WRITE: begin
                    gen_token <= {`TOKEN_WIDTH{1'b0}};
                    gen_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= REGISTER_ID;
                    gen_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= 8'd0;
                    gen_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                    gen_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'h01;
                    gen_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= 16'd0;
                    gen_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= new_value;
                    gen_valid <= 1'b1;
                    if (gen_valid && reg_in_ready) begin
                        gen_valid <= 1'b0;
                        state <= ST_DISPLAY;
                    end
                end

                ST_DISPLAY: begin
                    state <= ST_IDLE;
                end
            endcase
        end
    end

    // ========================================================================
    // LED Output
    // ========================================================================
    assign led = ~dbg_reg0[5:0];

    // ========================================================================
    // UART (stub for test)
    // ========================================================================
    assign uart_tx = 1'b1;

    // ========================================================================
    // Debug outputs for simulation
    // ========================================================================
    wire [63:0] dbg_register_value = dbg_reg0;
    wire [2:0]  dbg_state = state;
    wire        dbg_btn_valid = btn_valid;
    wire        dbg_btn_ready = btn_ready;
    wire [63:0] dbg_btn_value = btn_value;

endmodule
