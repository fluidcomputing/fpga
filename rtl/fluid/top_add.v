// FLUID add.json Demo Top Level
// Validates: 2 + 3 = 5
// Tang Primer 20K with Dock ext-board

`include "token_defs.vh"

module top_add (
    input  wire clk,          // 27 MHz
    output wire [5:0] led,    // Status LEDs
    output wire uart_tx       // UART TX for result output
);

    // Reset generation (longer delay for stability)
    reg [15:0] rst_cnt = 16'd0;
    wire rst_n = (rst_cnt == 16'hFFFF);
    always @(posedge clk) begin
        if (rst_cnt != 16'hFFFF)
            rst_cnt <= rst_cnt + 1;
    end

    // Single auto-start pulse after reset
    reg [1:0] start_state;
    reg start_pulse;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            start_state <= 2'd0;
            start_pulse <= 1'b0;
        end else begin
            start_pulse <= 1'b0;
            case (start_state)
                2'd0: start_state <= 2'd1;  // Wait one cycle
                2'd1: begin
                    start_pulse <= 1'b1;    // Pulse
                    start_state <= 2'd2;
                end
                2'd2: ;  // Done, stay here
            endcase
        end
    end

    // Token ROM
    wire [`TOKEN_WIDTH-1:0] rom_token;
    wire rom_valid, rom_ready, rom_done;
    wire [3:0] rom_idx;

    token_rom #(.NUM_TOKENS(3)) u_rom (
        .clk(clk),
        .rst_n(rst_n),
        .start(start_pulse),
        .out_token(rom_token),
        .out_valid(rom_valid),
        .out_ready(rom_ready),
        .done(rom_done),
        .token_idx(rom_idx)
    );

    // Router
    wire [`TOKEN_WIDTH-1:0] alu_in_token, sink_in_token;
    wire alu_in_valid, alu_in_ready;
    wire sink_in_valid, sink_in_ready;

    wire [`TOKEN_WIDTH-1:0] alu_out_token;
    wire alu_out_valid, alu_out_ready;

    wire dbg_route_to_alu, dbg_route_to_sink, dbg_token_accepted;
    router u_router (
        .clk(clk),
        .rst_n(rst_n),
        // From ROM
        .in0_token(rom_token),
        .in0_valid(rom_valid),
        .in0_ready(rom_ready),
        // From ALU output (feedback)
        .in1_token(alu_out_token),
        .in1_valid(alu_out_valid),
        .in1_ready(alu_out_ready),
        // To ALU
        .alu_token(alu_in_token),
        .alu_valid(alu_in_valid),
        .alu_ready(alu_in_ready),
        // To Sink
        .sink_token(sink_in_token),
        .sink_valid(sink_in_valid),
        .sink_ready(sink_in_ready),
        // Debug
        .dbg_route_to_alu(dbg_route_to_alu),
        .dbg_route_to_sink(dbg_route_to_sink),
        .dbg_token_accepted(dbg_token_accepted)
    );

    // ALU PE
    wire dbg_port0_valid, dbg_port1_valid, dbg_port2_valid, dbg_fire;
    pe_alu #(
        .PE_ID(16'h1000),
        .OUTPUT_DEST(16'hFFFF),  // -> Sink
        .OUTPUT_PORT(8'd0)
    ) u_alu (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(alu_in_token),
        .in_valid(alu_in_valid),
        .in_ready(alu_in_ready),
        .out_token(alu_out_token),
        .out_valid(alu_out_valid),
        .out_ready(alu_out_ready),
        .dbg_port0_valid(dbg_port0_valid),
        .dbg_port1_valid(dbg_port1_valid),
        .dbg_port2_valid(dbg_port2_valid),
        .dbg_fire(dbg_fire)
    );

    // Sink PE
    wire [`TOKEN_WIDTH-1:0] sink_out_token;
    wire sink_out_valid, sink_out_ready;
    wire [3:0] sink_count;

    pe_sink #(.DEPTH(8)) u_sink (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(sink_in_token),
        .in_valid(sink_in_valid),
        .in_ready(sink_in_ready),
        .out_token(sink_out_token),
        .out_valid(sink_out_valid),
        .out_ready(sink_out_ready),
        .count(sink_count)
    );

    // Sink doesn't need to output for now (debug UART handles monitoring)
    assign sink_out_ready = 1'b0;

    // Debug UART Monitor - captures token transfers and sends ASCII debug
    // Format: "X:DDDD/PP/TT=VVVVVVVVVVVVVVVV\r\n"
    //   X = R (ROM), A (ALU in), O (ALU out), S (Sink)
    localparam UART_DIV = 234;  // 27MHz / 115200

    debug_uart #(.CLK_DIV(UART_DIV)) u_debug (
        .clk(clk),
        .rst_n(rst_n),
        // Spy on ROM output
        .rom_token(rom_token),
        .rom_valid(rom_valid),
        .rom_ready(rom_ready),
        // Spy on Router->ALU
        .alu_in_token(alu_in_token),
        .alu_in_valid(alu_in_valid),
        .alu_in_ready(alu_in_ready),
        // Spy on ALU->Router
        .alu_out_token(alu_out_token),
        .alu_out_valid(alu_out_valid),
        .alu_out_ready(alu_out_ready),
        // Spy on Router->Sink
        .sink_in_token(sink_in_token),
        .sink_in_valid(sink_in_valid),
        .sink_in_ready(sink_in_ready),
        // Trigger
        .start_trigger(start_pulse),
        // UART output
        .uart_tx(uart_tx),
        .busy()
    );

    // LED DEBUG (active-low: 0 = ON)
    reg [26:0] heartbeat = 27'd0;
    always @(posedge clk) heartbeat <= heartbeat + 1;

    // Debug: Router + ALU states (STICKY - show if EVER happened)
    assign led[5] = ~heartbeat[26];           // Heartbeat
    assign led[4] = ~rom_done;                // ROM done?
    assign led[3] = ~dbg_token_accepted;      // Router EVER accepted a token?
    assign led[2] = ~dbg_route_to_alu;        // Router EVER routed to ALU?
    assign led[1] = ~dbg_port0_valid;         // ALU port0 EVER had data?
    assign led[0] = ~dbg_fire;                // ALU EVER fired?

endmodule

// Simple UART transmitter (8N1)
module uart_tx #(
    parameter CLK_DIV = 234  // Clock divider for baud rate
)(
    input  wire clk,
    input  wire rst_n,
    input  wire [7:0] data,
    input  wire start,
    output reg  tx,
    output wire busy
);

    reg [3:0] bit_idx;
    reg [9:0] shift_reg;  // Stop + 8 data + start = 10 bits
    reg [15:0] clk_cnt;
    reg transmitting;

    assign busy = transmitting;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx <= 1'b1;  // Idle high
            transmitting <= 1'b0;
            bit_idx <= 4'd0;
            clk_cnt <= 16'd0;
            shift_reg <= 10'h3FF;
        end else begin
            if (start && !transmitting) begin
                // Load: {stop=1, data[7:0], start=0}
                // LSB goes out first, so shift_reg[0] = start bit
                transmitting <= 1'b1;
                shift_reg <= {1'b1, data, 1'b0};
                bit_idx <= 4'd0;
                clk_cnt <= 16'd0;
            end else if (transmitting) begin
                if (clk_cnt == 16'd0) begin
                    // Output current bit
                    tx <= shift_reg[0];
                end

                if (clk_cnt >= CLK_DIV - 1) begin
                    clk_cnt <= 16'd0;
                    if (bit_idx >= 4'd9) begin
                        // Done after 10 bits
                        transmitting <= 1'b0;
                        tx <= 1'b1;  // Back to idle
                    end else begin
                        bit_idx <= bit_idx + 1;
                        shift_reg <= {1'b1, shift_reg[9:1]};  // Shift right
                    end
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end
        end
    end

endmodule
