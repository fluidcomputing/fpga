// FLUID Accumulator Demo Top Level
// Tang Primer 20K with Dock ext-board
//
// Demonstrates pe_register and pe_branch in an accumulator:
//   - Button 0 (S1): CLEAR (set register to 0)
//   - Button 1 (S2): ADD 1 to register
//   - Button 2 (S3): ADD 2 to register
//   - Button 3 (S4): ADD 4 to register (for faster testing)
//
// Architecture:
//   Button → Branch (condition=button_id) → Clear path OR Add path
//   Clear path: Register WRITE value=0
//   Add path:   Register READ → ALU (add button_value) → Register WRITE
//
// For simplicity, this demo uses a state machine to orchestrate the
// read-modify-write sequence. Full dataflow would require pe_fork and
// pe_dispatcher for proper token coordination.

`include "token_defs.vh"
`include "pe_interface.vh"

module top_accum (
    input  wire clk,              // 27 MHz

    // Buttons (active-low from hardware)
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
    localparam [15:0] REGISTER_ID = 16'h4000;
    localparam [15:0] BRANCH_ID   = 16'h2000;
    localparam [15:0] ALU_ID      = 16'h1000;
    localparam [15:0] LED_SINK_ID = 16'hF100;

    // ========================================================================
    // Button PE - generates tokens on button press
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] btn_token;
    wire btn_valid;
    wire btn_ready;
    wire [3:0] btn_pressed;

    pe_button #(
        .PE_ID(16'hD000),
        .OUTPUT_DEST(16'h0000),  // Destination set by orchestrator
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
    // Orchestrates the read-modify-write sequence
    localparam ST_IDLE       = 3'd0;
    localparam ST_BRANCH     = 3'd1;
    localparam ST_CLEAR      = 3'd2;
    localparam ST_READ       = 3'd3;
    localparam ST_ADD        = 3'd4;
    localparam ST_WRITE      = 3'd5;
    localparam ST_DISPLAY    = 3'd6;

    reg [2:0] state;
    reg [63:0] btn_value;        // Captured button value
    reg [63:0] current_value;    // Read from register
    reg [63:0] new_value;        // After addition

    // Token generator for state machine
    reg [`TOKEN_WIDTH-1:0] gen_token;
    reg gen_valid;
    wire gen_ready;

    // Accept button when idle
    assign btn_ready = (state == ST_IDLE);

    // ========================================================================
    // Register PE - stores accumulated value
    // ========================================================================
    wire [`TOKEN_WIDTH-1:0] reg_in_token;
    wire reg_in_valid;
    wire reg_in_ready;
    wire [`TOKEN_WIDTH-1:0] reg_out_token;
    wire reg_out_valid;
    wire reg_out_ready;
    wire [63:0] dbg_reg0;

    pe_register #(
        .PE_ID(REGISTER_ID),
        .NUM_REGS(1),
        .OUTPUT_DEST(16'h0000),  // Set by state machine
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
    // State Machine Logic
    // ========================================================================
    wire [63:0] btn_token_value = `GET_VALUE(btn_token);
    wire [63:0] reg_out_value = `GET_VALUE(reg_out_token);

    // Map button values to add amounts: 0=clear, 1=add1, 2=add2, 3=add4
    wire [63:0] add_amount = (btn_value == 64'd0) ? 64'd0 :
                             (btn_value == 64'd1) ? 64'd1 :
                             (btn_value == 64'd2) ? 64'd2 :
                             (btn_value == 64'd3) ? 64'd4 : 64'd0;

    assign gen_ready = reg_in_ready;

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
                    // Decide: clear (btn=0) or add (btn!=0)
                    if (btn_value == 64'd0) begin
                        state <= ST_CLEAR;
                    end else begin
                        state <= ST_READ;
                    end
                end

                ST_CLEAR: begin
                    // WRITE 0 to register (single-token: flags=0x01, seq_id=0, value=0)
                    gen_token <= {`TOKEN_WIDTH{1'b0}};
                    gen_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= REGISTER_ID;
                    gen_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= 8'd0;
                    gen_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                    gen_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'h01;  // WRITE
                    gen_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= 16'd0; // reg[0]
                    gen_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= 64'd0;
                    gen_valid <= 1'b1;
                    if (gen_valid && reg_in_ready) begin
                        gen_valid <= 1'b0;
                        state <= ST_DISPLAY;
                    end
                end

                ST_READ: begin
                    // READ register (single-token: flags=0x00, seq_id=0)
                    gen_token <= {`TOKEN_WIDTH{1'b0}};
                    gen_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= REGISTER_ID;
                    gen_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= 8'd0;
                    gen_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                    gen_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'h00;  // READ
                    gen_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= 16'd0; // reg[0]
                    gen_valid <= 1'b1;
                    if (gen_valid && reg_in_ready) begin
                        gen_valid <= 1'b0;
                        state <= ST_ADD;
                    end
                end

                ST_ADD: begin
                    // Wait for register READ response
                    if (reg_out_valid) begin
                        current_value <= reg_out_value;
                        new_value <= reg_out_value + add_amount;
                        state <= ST_WRITE;
                    end
                end

                ST_WRITE: begin
                    // WRITE new_value to register
                    gen_token <= {`TOKEN_WIDTH{1'b0}};
                    gen_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= REGISTER_ID;
                    gen_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= 8'd0;
                    gen_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                    gen_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'h01;  // WRITE
                    gen_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= 16'd0; // reg[0]
                    gen_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= new_value;
                    gen_valid <= 1'b1;
                    if (gen_valid && reg_in_ready) begin
                        gen_valid <= 1'b0;
                        state <= ST_DISPLAY;
                    end
                end

                ST_DISPLAY: begin
                    // Wait one cycle for register to update, then go idle
                    state <= ST_IDLE;
                end
            endcase
        end
    end

    // ========================================================================
    // LED Output (show register value)
    // ========================================================================
    // LEDs are active-low on Tang Primer 20K
    assign led = ~dbg_reg0[5:0];

    // ========================================================================
    // UART Debug Output
    // ========================================================================
    pe_uart_io #(
        .PE_ID(16'hC000),
        .CLK_DIV(234)  // 27MHz / 115200 = 234
    ) u_uart_io (
        .clk(clk),
        .rst_n(rst_n),
        .mode(1'b0),  // Debug mode

        // Not using OUTPUT mode
        .in_token({`TOKEN_WIDTH{1'b0}}),
        .in_valid(1'b0),
        .in_ready(),

        // DEBUG mode: sniff button and register
        .dbg_token_a(btn_token),
        .dbg_valid_a(btn_valid && btn_ready),
        .dbg_ready_a(1'b1),
        .dbg_label_a(8'h42),  // 'B' for Button

        .dbg_token_b(reg_out_token),
        .dbg_valid_b(reg_out_valid),
        .dbg_ready_b(1'b1),
        .dbg_label_b(8'h52),  // 'R' for Register

        .dbg_token_c(gen_token),
        .dbg_valid_c(gen_valid && reg_in_ready),
        .dbg_ready_c(1'b1),
        .dbg_label_c(8'h47),  // 'G' for Generated

        .dbg_token_d({`TOKEN_WIDTH{1'b0}}),
        .dbg_valid_d(1'b0),
        .dbg_ready_d(1'b0),
        .dbg_label_d(8'h00),

        .uart_tx(uart_tx),
        .busy()
    );

endmodule
