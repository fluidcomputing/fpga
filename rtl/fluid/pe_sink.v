// FLUID Sink Processing Element
// Accepts all tokens, stores in buffer for output (UART/debug)
// PE ID: 0xFFFF (hardcoded)

`include "token_defs.vh"

module pe_sink #(
    parameter DEPTH = 8  // Number of tokens to buffer
)(
    input  wire clk,
    input  wire rst_n,

    // Input token interface (from router)
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,

    // Output interface (to UART or debug)
    output wire [`TOKEN_WIDTH-1:0] out_token,
    output wire                    out_valid,
    input  wire                    out_ready,

    // Status
    output wire [3:0]              count      // Number of tokens stored
);

    localparam PTR_WIDTH = $clog2(DEPTH);

    // FIFO storage
    reg [`TOKEN_WIDTH-1:0] buffer [0:DEPTH-1];
    reg [PTR_WIDTH:0] wr_ptr;
    reg [PTR_WIDTH:0] rd_ptr;

    wire full  = (wr_ptr[PTR_WIDTH] != rd_ptr[PTR_WIDTH]) &&
                 (wr_ptr[PTR_WIDTH-1:0] == rd_ptr[PTR_WIDTH-1:0]);
    wire empty = (wr_ptr == rd_ptr);

    // Accept tokens for Sink (0xFFFF) when not full
    wire [15:0] in_dest = `GET_DEST(in_token);
    wire token_for_us = (in_dest == `PE_SINK);
    assign in_ready = token_for_us && !full;

    // FIFO write
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_ptr <= 0;
        end else if (in_valid && in_ready) begin
            buffer[wr_ptr[PTR_WIDTH-1:0]] <= in_token;
            wr_ptr <= wr_ptr + 1;
        end
    end

    // FIFO read
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_ptr <= 0;
        end else if (out_valid && out_ready) begin
            rd_ptr <= rd_ptr + 1;
        end
    end

    assign out_token = buffer[rd_ptr[PTR_WIDTH-1:0]];
    assign out_valid = !empty;
    assign count = wr_ptr - rd_ptr;

endmodule
