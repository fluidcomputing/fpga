// FLUID Token ROM - Register-based (prevents constant optimization)
// Tokens stored in registers initialized at reset

`include "token_defs.vh"

module token_rom_reg #(
    parameter NUM_TOKENS = 3
)(
    input  wire clk,
    input  wire rst_n,
    input  wire start,

    output reg  [`TOKEN_WIDTH-1:0] out_token,
    output reg                     out_valid,
    input  wire                    out_ready,

    output wire                    done,
    output wire [3:0]              token_idx
);

    // Store tokens in registers (not localparam)
    (* syn_keep = 1, syn_preserve = 1 *) reg [`TOKEN_WIDTH-1:0] tokens [0:2];

    // State machine
    localparam S_IDLE = 2'd0;
    localparam S_INJECT = 2'd1;
    localparam S_DONE = 2'd2;

    reg [1:0] state;
    reg [3:0] idx;

    assign done = (state == S_DONE);
    assign token_idx = idx;

    // Initialize tokens at reset
    always @(posedge clk) begin
        if (!rst_n) begin
            // Token 0: Operand A = 2 -> ALU port 0
            tokens[0] <= {
                16'h1000,   // dest: ALU
                8'h00,      // port: 0
                8'h02,      // type: Uint64
                8'h00,      // req_id
                8'h00,      // flags
                16'h0000,   // seq_id
                64'd2,      // value: 2
                128'd0      // cap + reserved
            };
            // Token 1: Operand B = 3 -> ALU port 1
            tokens[1] <= {
                16'h1000,   // dest: ALU
                8'h01,      // port: 1
                8'h02,      // type: Uint64
                8'h00, 8'h00, 16'h0000,
                64'd3,      // value: 3
                128'd0
            };
            // Token 2: Operation = ADD -> ALU port 2
            tokens[2] <= {
                16'h1000,   // dest: ALU
                8'h02,      // port: 2
                8'h02,      // type: Uint64
                8'h00, 8'h00, 16'h0000,
                64'd0,      // value: 0 (ADD)
                128'd0
            };
        end
    end

    // State machine
    always @(posedge clk) begin
        if (!rst_n) begin
            state <= S_IDLE;
            idx <= 4'd0;
            out_valid <= 1'b0;
            out_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            case (state)
                S_IDLE: begin
                    if (start) begin
                        state <= S_INJECT;
                        idx <= 4'd0;
                        out_valid <= 1'b1;
                        out_token <= tokens[0];
                    end
                end

                S_INJECT: begin
                    if (out_valid && out_ready) begin
                        if (idx >= NUM_TOKENS - 1) begin
                            state <= S_DONE;
                            out_valid <= 1'b0;
                        end else begin
                            idx <= idx + 1;
                            out_token <= tokens[idx + 1];
                        end
                    end
                end

                S_DONE: begin
                    out_valid <= 1'b0;
                end
            endcase
        end
    end

endmodule
