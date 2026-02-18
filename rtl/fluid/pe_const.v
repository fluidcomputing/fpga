// FLUID Constant Generator Processing Element
// When triggered by input, outputs a constant token
//
// Input token triggers output, but its value is discarded
// Output token has configurable constant fields

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_const #(
    parameter [15:0] PE_ID      = 16'h6100,
    parameter [15:0] OUT_DEST   = 16'hFFFF,
    parameter [7:0]  OUT_PORT   = 8'd0,
    parameter [7:0]  OUT_TYPE   = `TTYPE_UINT64,
    parameter [7:0]  OUT_FLAGS  = 8'h00,
    parameter [15:0] OUT_SEQ_ID = 16'd0,
    parameter [63:0] OUT_VALUE  = 64'd0
)(
    input  wire clk,
    input  wire rst_n,

    // Input trigger
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,

    // Output token
    output reg  [`TOKEN_WIDTH-1:0] out_token,
    output reg                     out_valid,
    input  wire                    out_ready,

    // Debug
    output wire dbg_triggered
);

    // State
    reg triggered;
    reg trigger_pulse;

    assign in_ready = !triggered;
    assign dbg_triggered = trigger_pulse;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            triggered <= 1'b0;
            trigger_pulse <= 1'b0;
            out_token <= {`TOKEN_WIDTH{1'b0}};
            out_valid <= 1'b0;
        end else begin
            trigger_pulse <= 1'b0;

            if (!triggered && in_valid) begin
                // Triggered - generate constant output
                triggered <= 1'b1;
                trigger_pulse <= 1'b1;

                out_token <= {`TOKEN_WIDTH{1'b0}};
                out_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUT_DEST;
                out_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUT_PORT;
                out_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= OUT_TYPE;
                out_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= OUT_FLAGS;
                out_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= OUT_SEQ_ID;
                out_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= OUT_VALUE;
                out_valid <= 1'b1;
            end

            if (triggered && out_valid && out_ready) begin
                out_valid <= 1'b0;
                triggered <= 1'b0;
            end
        end
    end

endmodule
