// FLUID Register/Branch PE Test Top Module
// Tests pe_register (dual-mode) and pe_branch
//
// Test setup:
//   1. ROM sends single-token READ to register (should return 0)
//   2. ROM sends single-token WRITE to register (value=42)
//   3. ROM sends single-token READ to register (should return 42)
//   4. Branch test: condition=1 routes to true sink, condition=0 routes to false sink

`include "token_defs.vh"
`include "pe_interface.vh"

module top_register_test (
    input  wire clk,
    input  wire rst_n_ext  // External reset for testbench control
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

    // Start pulse
    reg rst_n_d;
    wire start_pulse = rst_n && !rst_n_d;
    always @(posedge clk) rst_n_d <= rst_n;

    // ========================================================================
    // PE IDs
    // ========================================================================
    localparam [15:0] REGISTER_ID   = 16'h4000;
    localparam [15:0] BRANCH_ID     = 16'h2000;
    localparam [15:0] TRUE_SINK_ID  = 16'hF001;
    localparam [15:0] FALSE_SINK_ID = 16'hF002;
    localparam [15:0] REG_SINK_ID   = 16'hF003;

    // ========================================================================
    // Test Token Generator (ROM)
    // ========================================================================
    localparam ROM_IDLE    = 3'd0;
    localparam ROM_SEND    = 3'd1;
    localparam ROM_WAIT    = 3'd2;
    localparam ROM_NEXT    = 3'd3;
    localparam ROM_DONE    = 3'd4;

    reg [2:0] rom_state;
    reg [3:0] rom_idx;
    reg [`TOKEN_WIDTH-1:0] rom_token;
    reg rom_valid;
    wire rom_ready;

    // Test sequence:
    // 0: READ reg[0] (single-token, should return 0)
    // 1: WRITE reg[0] = 42 (single-token)
    // 2: READ reg[0] (single-token, should return 42)
    // 3: Branch condition=1 to port 0
    // 4: Branch data=99 to port 1 (should route to true sink)
    // 5: Branch condition=0 to port 0
    // 6: Branch data=77 to port 1 (should route to false sink)

    localparam NUM_TOKENS = 7;

    // Build tokens based on index
    wire [`TOKEN_WIDTH-1:0] test_tokens [0:NUM_TOKENS-1];

    // Token 0: READ reg[0] (flags=0x00, sequence_id=0)
    assign test_tokens[0][`TOKEN_DEST_HI:`TOKEN_DEST_LO] = REGISTER_ID;
    assign test_tokens[0][`TOKEN_PORT_HI:`TOKEN_PORT_LO] = 8'd0;
    assign test_tokens[0][`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] = `TTYPE_UINT64;
    assign test_tokens[0][`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] = 8'd1;  // req_id=1
    assign test_tokens[0][`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] = 8'h00;   // READ
    assign test_tokens[0][`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] = 16'd0; // reg index 0
    assign test_tokens[0][`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] = 64'd0;
    assign test_tokens[0][`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] = 128'd0;

    // Token 1: WRITE reg[0] = 42 (flags=0x01, sequence_id=0)
    assign test_tokens[1][`TOKEN_DEST_HI:`TOKEN_DEST_LO] = REGISTER_ID;
    assign test_tokens[1][`TOKEN_PORT_HI:`TOKEN_PORT_LO] = 8'd0;
    assign test_tokens[1][`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] = `TTYPE_UINT64;
    assign test_tokens[1][`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] = 8'd2;  // req_id=2
    assign test_tokens[1][`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] = 8'h01;   // WRITE
    assign test_tokens[1][`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] = 16'd0; // reg index 0
    assign test_tokens[1][`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] = 64'd42;
    assign test_tokens[1][`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] = 128'd0;

    // Token 2: READ reg[0] again (should return 42)
    assign test_tokens[2][`TOKEN_DEST_HI:`TOKEN_DEST_LO] = REGISTER_ID;
    assign test_tokens[2][`TOKEN_PORT_HI:`TOKEN_PORT_LO] = 8'd0;
    assign test_tokens[2][`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] = `TTYPE_UINT64;
    assign test_tokens[2][`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] = 8'd3;  // req_id=3
    assign test_tokens[2][`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] = 8'h00;   // READ
    assign test_tokens[2][`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] = 16'd0; // reg index 0
    assign test_tokens[2][`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] = 64'd0;
    assign test_tokens[2][`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] = 128'd0;

    // Token 3: Branch condition=1 (port 0)
    assign test_tokens[3][`TOKEN_DEST_HI:`TOKEN_DEST_LO] = BRANCH_ID;
    assign test_tokens[3][`TOKEN_PORT_HI:`TOKEN_PORT_LO] = 8'd0;      // condition port
    assign test_tokens[3][`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] = `TTYPE_UINT64;
    assign test_tokens[3][`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] = 8'd4;
    assign test_tokens[3][`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] = 8'h00;
    assign test_tokens[3][`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] = 16'd0;
    assign test_tokens[3][`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] = 64'd1;   // true condition
    assign test_tokens[3][`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] = 128'd0;

    // Token 4: Branch data=99 (port 1) -> should go to true sink
    assign test_tokens[4][`TOKEN_DEST_HI:`TOKEN_DEST_LO] = BRANCH_ID;
    assign test_tokens[4][`TOKEN_PORT_HI:`TOKEN_PORT_LO] = 8'd1;      // data port
    assign test_tokens[4][`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] = `TTYPE_UINT64;
    assign test_tokens[4][`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] = 8'd5;
    assign test_tokens[4][`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] = 8'h00;
    assign test_tokens[4][`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] = 16'd0;
    assign test_tokens[4][`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] = 64'd99;
    assign test_tokens[4][`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] = 128'd0;

    // Token 5: Branch condition=0 (port 0)
    assign test_tokens[5][`TOKEN_DEST_HI:`TOKEN_DEST_LO] = BRANCH_ID;
    assign test_tokens[5][`TOKEN_PORT_HI:`TOKEN_PORT_LO] = 8'd0;      // condition port
    assign test_tokens[5][`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] = `TTYPE_UINT64;
    assign test_tokens[5][`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] = 8'd6;
    assign test_tokens[5][`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] = 8'h00;
    assign test_tokens[5][`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] = 16'd0;
    assign test_tokens[5][`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] = 64'd0;   // false condition
    assign test_tokens[5][`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] = 128'd0;

    // Token 6: Branch data=77 (port 1) -> should go to false sink
    assign test_tokens[6][`TOKEN_DEST_HI:`TOKEN_DEST_LO] = BRANCH_ID;
    assign test_tokens[6][`TOKEN_PORT_HI:`TOKEN_PORT_LO] = 8'd1;      // data port
    assign test_tokens[6][`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] = `TTYPE_UINT64;
    assign test_tokens[6][`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] = 8'd7;
    assign test_tokens[6][`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] = 8'h00;
    assign test_tokens[6][`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] = 16'd0;
    assign test_tokens[6][`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] = 64'd77;
    assign test_tokens[6][`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] = 128'd0;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rom_state <= ROM_IDLE;
            rom_idx <= 4'd0;
            rom_valid <= 1'b0;
            rom_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            case (rom_state)
                ROM_IDLE: begin
                    if (start_pulse) begin
                        rom_state <= ROM_SEND;
                        rom_idx <= 4'd0;
                    end
                end

                ROM_SEND: begin
                    rom_token <= test_tokens[rom_idx];
                    rom_valid <= 1'b1;
                    rom_state <= ROM_WAIT;
                end

                ROM_WAIT: begin
                    if (rom_valid && rom_ready) begin
                        rom_valid <= 1'b0;
                        rom_state <= ROM_NEXT;
                    end
                end

                ROM_NEXT: begin
                    if (rom_idx == NUM_TOKENS - 1) begin
                        rom_state <= ROM_DONE;
                    end else begin
                        rom_idx <= rom_idx + 1;
                        rom_state <= ROM_SEND;
                    end
                end

                ROM_DONE: begin
                    rom_valid <= 1'b0;
                end
            endcase
        end
    end

    // ========================================================================
    // Simple Router (routes based on destination)
    // ========================================================================
    // ROM output
    wire [`TOKEN_WIDTH-1:0] rom_out_token = rom_token;
    wire rom_out_valid = rom_valid;

    // Register output
    wire [`TOKEN_WIDTH-1:0] reg_out_token;
    wire reg_out_valid;
    wire reg_out_ready;

    // Branch output
    wire [`TOKEN_WIDTH-1:0] branch_out_token;
    wire branch_out_valid;
    wire branch_out_ready;

    // Route ROM tokens to Register or Branch based on destination
    wire [15:0] rom_dest = `GET_DEST(rom_token);
    wire rom_to_reg = (rom_dest == REGISTER_ID);
    wire rom_to_branch = (rom_dest == BRANCH_ID);

    // Register input
    wire [`TOKEN_WIDTH-1:0] reg_in_token = rom_token;
    wire reg_in_valid = rom_valid && rom_to_reg;
    wire reg_in_ready;

    // Branch input
    wire [`TOKEN_WIDTH-1:0] branch_in_token = rom_token;
    wire branch_in_valid = rom_valid && rom_to_branch;
    wire branch_in_ready;

    // ROM ready when target accepts
    assign rom_ready = (rom_to_reg && reg_in_ready) || (rom_to_branch && branch_in_ready);

    // ========================================================================
    // Register PE (single-token mode test)
    // ========================================================================
    wire [63:0] dbg_reg0;

    pe_register #(
        .PE_ID(REGISTER_ID),
        .NUM_REGS(4),
        .OUTPUT_DEST(REG_SINK_ID),
        .OUTPUT_PORT(8'd0),
        .EMIT_ON_WRITE(1)
    ) u_register (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(reg_in_token),
        .in_valid(reg_in_valid),
        .in_ready(reg_in_ready),
        .out_token(reg_out_token),
        .out_valid(reg_out_valid),
        .out_ready(reg_out_ready),
        .dbg_busy(),
        .dbg_reg0(dbg_reg0)
    );

    // ========================================================================
    // Branch PE
    // ========================================================================
    wire dbg_branch_fired;
    wire dbg_branch_took_true;

    pe_branch #(
        .PE_ID(BRANCH_ID),
        .TRUE_DEST(TRUE_SINK_ID),
        .TRUE_PORT(8'd0),
        .FALSE_DEST(FALSE_SINK_ID),
        .FALSE_PORT(8'd0)
    ) u_branch (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(branch_in_token),
        .in_valid(branch_in_valid),
        .in_ready(branch_in_ready),
        .out_token(branch_out_token),
        .out_valid(branch_out_valid),
        .out_ready(branch_out_ready),
        .dbg_busy(),
        .dbg_fired(dbg_branch_fired),
        .dbg_took_true(dbg_branch_took_true)
    );

    // ========================================================================
    // Sinks (collect outputs)
    // ========================================================================
    // Register sink
    reg [63:0] reg_sink_value;
    reg [7:0]  reg_sink_count;
    reg [7:0]  reg_sink_last_req_id;

    assign reg_out_ready = 1'b1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            reg_sink_value <= 64'd0;
            reg_sink_count <= 8'd0;
            reg_sink_last_req_id <= 8'd0;
        end else if (reg_out_valid && reg_out_ready) begin
            reg_sink_value <= `GET_VALUE(reg_out_token);
            reg_sink_count <= reg_sink_count + 1;
            reg_sink_last_req_id <= `GET_REQ_ID(reg_out_token);
        end
    end

    // True sink (for branch true path)
    reg [63:0] true_sink_value;
    reg [7:0]  true_sink_count;

    // False sink (for branch false path)
    reg [63:0] false_sink_value;
    reg [7:0]  false_sink_count;

    // Route branch output to correct sink
    wire [15:0] branch_dest = `GET_DEST(branch_out_token);
    wire branch_to_true = (branch_dest == TRUE_SINK_ID);
    wire branch_to_false = (branch_dest == FALSE_SINK_ID);

    assign branch_out_ready = 1'b1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            true_sink_value <= 64'd0;
            true_sink_count <= 8'd0;
            false_sink_value <= 64'd0;
            false_sink_count <= 8'd0;
        end else if (branch_out_valid && branch_out_ready) begin
            if (branch_to_true) begin
                true_sink_value <= `GET_VALUE(branch_out_token);
                true_sink_count <= true_sink_count + 1;
            end
            if (branch_to_false) begin
                false_sink_value <= `GET_VALUE(branch_out_token);
                false_sink_count <= false_sink_count + 1;
            end
        end
    end

    // ========================================================================
    // Debug outputs for simulation
    // ========================================================================
    wire        dbg_rom_done = (rom_state == ROM_DONE);
    wire [3:0]  dbg_rom_idx = rom_idx;
    wire [63:0] dbg_reg_sink_value = reg_sink_value;
    wire [7:0]  dbg_reg_sink_count = reg_sink_count;
    wire [7:0]  dbg_reg_sink_req_id = reg_sink_last_req_id;
    wire [63:0] dbg_true_sink_value = true_sink_value;
    wire [7:0]  dbg_true_sink_count = true_sink_count;
    wire [63:0] dbg_false_sink_value = false_sink_value;
    wire [7:0]  dbg_false_sink_count = false_sink_count;
    wire [63:0] dbg_register_0 = dbg_reg0;

endmodule
