// FLUID PE Output Stage
// Reusable output token generation and routing
//
// Takes computation result and packages it into a token with proper routing.
// Handles backpressure from router.
//
// Usage:
//   pe_output_stage #(.OUTPUT_DEST(16'hFFFF), .OUTPUT_PORT(8'd0)) output_stage (
//       .clk(clk), .rst_n(rst_n),
//       .result_value(result), .result_valid(fire),
//       .meta_req_id(req_id), .meta_flags(flags), .meta_seq_id(seq_id),
//       .out_token(out_token), .out_valid(out_valid), .out_ready(out_ready),
//       .busy(output_busy)
//   );

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_output_stage #(
    parameter [15:0] OUTPUT_DEST = `PE_ID_SINK,  // Where to send output
    parameter [7:0]  OUTPUT_PORT = 8'd0,          // Port on destination
    parameter [7:0]  OUTPUT_TYPE = `TTYPE_UINT64  // Token type
)(
    input  wire clk,
    input  wire rst_n,

    // Result input (from PE core)
    input  wire [63:0] result_value,
    input  wire        result_valid,  // Pulse when result ready
    output wire        result_ack,    // Result consumed

    // Metadata to include in output token
    input  wire [7:0]  meta_req_id,
    input  wire [7:0]  meta_flags,
    input  wire [15:0] meta_seq_id,

    // Token output (to router)
    output reg  [`TOKEN_WIDTH-1:0] out_token,
    output reg                     out_valid,
    input  wire                    out_ready,

    // Status
    output wire                    busy
);

    // Output stage is busy when holding a token
    assign busy = out_valid;
    assign result_ack = result_valid && (!out_valid || out_ready);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            out_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            // Clear output when accepted
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
            end

            // Latch new result
            if (result_valid && result_ack) begin
                out_valid <= 1'b1;
                // Build token
                out_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO]     <= OUTPUT_DEST;
                out_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO]     <= OUTPUT_PORT;
                out_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO]     <= OUTPUT_TYPE;
                out_token[`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] <= meta_req_id;
                out_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO]   <= meta_flags;
                out_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= meta_seq_id;
                out_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO]   <= result_value;
                // Clear capability/reserved fields
                out_token[`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO]   <= 128'd0;
            end
        end
    end

endmodule
