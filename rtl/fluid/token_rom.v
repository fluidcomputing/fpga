// FLUID Token ROM
// Combinational token constants (no reset timing issues)

`include "token_defs.vh"

module token_rom #(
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

    // Tokens as wires - always available
    wire [`TOKEN_WIDTH-1:0] token0 = {16'h1000, 8'h00, 8'h02, 8'h00, 8'h00, 16'h0000, 64'd2, 128'd0};
    wire [`TOKEN_WIDTH-1:0] token1 = {16'h1000, 8'h01, 8'h02, 8'h00, 8'h00, 16'h0000, 64'd3, 128'd0};
    wire [`TOKEN_WIDTH-1:0] token2 = {16'h1000, 8'h02, 8'h02, 8'h00, 8'h00, 16'h0000, 64'd0, 128'd0};

    // State machine
    localparam S_IDLE = 2'd0;
    localparam S_INJECT = 2'd1;
    localparam S_DONE = 2'd2;

    reg [1:0] state;
    reg [3:0] idx;

    assign done = (state == S_DONE);
    assign token_idx = idx;

    // Select next token
    wire [`TOKEN_WIDTH-1:0] next_token = (idx == 0) ? token1 :
                                          (idx == 1) ? token2 : {`TOKEN_WIDTH{1'b0}};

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
                        out_token <= token0;
                    end
                end

                S_INJECT: begin
                    if (out_valid && out_ready) begin
                        if (idx >= NUM_TOKENS - 1) begin
                            state <= S_DONE;
                            out_valid <= 1'b0;
                        end else begin
                            idx <= idx + 1;
                            out_token <= next_token;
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
