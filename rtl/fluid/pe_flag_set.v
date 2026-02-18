// FLUID Flag-Setting PE
// Takes input token and outputs it with modified flags
// Used to convert ALU output to WRITE token (flags=0x01)

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_flag_set #(
    parameter [15:0] PE_ID     = 16'h6200,
    parameter [15:0] OUT_DEST  = 16'hFFFF,
    parameter [7:0]  OUT_PORT  = 8'd0,
    parameter [7:0]  OUT_FLAGS = 8'h01   // Default: WRITE flag
)(
    input  wire clk,
    input  wire rst_n,

    // Input token
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,

    // Output token
    output reg  [`TOKEN_WIDTH-1:0] out_token,
    output reg                     out_valid,
    input  wire                    out_ready
);

    reg busy;

    assign in_ready = !busy;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 1'b0;
            out_token <= {`TOKEN_WIDTH{1'b0}};
            out_valid <= 1'b0;
        end else begin
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
                busy <= 1'b0;
            end

            if (!busy && in_valid) begin
                busy <= 1'b1;
                // Copy token but change dest, port, and flags
                out_token <= in_token;
                out_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUT_DEST;
                out_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUT_PORT;
                out_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= OUT_FLAGS;
                out_valid <= 1'b1;
            end
        end
    end

endmodule
