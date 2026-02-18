// FLUID Fork Processing Element
// Duplicates input token to multiple outputs
//
// When input arrives, copies to all enabled outputs
// Waits until ALL outputs accept before completing

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_fork #(
    parameter [15:0] PE_ID       = 16'h6000,
    parameter        NUM_OUTPUTS = 2,
    parameter [15:0] OUT0_DEST   = 16'hFFFF,
    parameter [7:0]  OUT0_PORT   = 8'd0,
    parameter [15:0] OUT1_DEST   = 16'hFFFF,
    parameter [7:0]  OUT1_PORT   = 8'd0,
    parameter [15:0] OUT2_DEST   = 16'hFFFF,
    parameter [7:0]  OUT2_PORT   = 8'd0,
    parameter [15:0] OUT3_DEST   = 16'hFFFF,
    parameter [7:0]  OUT3_PORT   = 8'd0
)(
    input  wire clk,
    input  wire rst_n,

    // Input token
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,

    // Output tokens
    output reg  [`TOKEN_WIDTH-1:0] out_token_0,
    output reg                     out_valid_0,
    input  wire                    out_ready_0,

    output reg  [`TOKEN_WIDTH-1:0] out_token_1,
    output reg                     out_valid_1,
    input  wire                    out_ready_1,

    output reg  [`TOKEN_WIDTH-1:0] out_token_2,
    output reg                     out_valid_2,
    input  wire                    out_ready_2,

    output reg  [`TOKEN_WIDTH-1:0] out_token_3,
    output reg                     out_valid_3,
    input  wire                    out_ready_3,

    // Debug
    output wire dbg_busy
);

    // State
    reg busy;
    reg [3:0] accepted;  // Which outputs have been accepted
    reg [`TOKEN_WIDTH-1:0] held_token;

    // Mask of enabled outputs
    wire [3:0] enabled = (NUM_OUTPUTS >= 4) ? 4'b1111 :
                         (NUM_OUTPUTS == 3) ? 4'b0111 :
                         (NUM_OUTPUTS == 2) ? 4'b0011 :
                                              4'b0001;

    // All enabled outputs have been accepted
    wire all_accepted = ((accepted | ~enabled) == 4'b1111);

    // Ready to accept new input when not busy
    assign in_ready = !busy;
    assign dbg_busy = busy;

    // Build output tokens with correct destinations
    wire [`TOKEN_WIDTH-1:0] token_base = held_token;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 1'b0;
            accepted <= 4'b0000;
            held_token <= {`TOKEN_WIDTH{1'b0}};
            out_token_0 <= {`TOKEN_WIDTH{1'b0}};
            out_token_1 <= {`TOKEN_WIDTH{1'b0}};
            out_token_2 <= {`TOKEN_WIDTH{1'b0}};
            out_token_3 <= {`TOKEN_WIDTH{1'b0}};
            out_valid_0 <= 1'b0;
            out_valid_1 <= 1'b0;
            out_valid_2 <= 1'b0;
            out_valid_3 <= 1'b0;
        end else begin
            // Accept input
            if (!busy && in_valid) begin
                busy <= 1'b1;
                accepted <= 4'b0000;
                held_token <= in_token;

                // Set up output 0
                if (NUM_OUTPUTS >= 1) begin
                    out_token_0 <= in_token;
                    out_token_0[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUT0_DEST;
                    out_token_0[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUT0_PORT;
                    out_valid_0 <= 1'b1;
                end

                // Set up output 1
                if (NUM_OUTPUTS >= 2) begin
                    out_token_1 <= in_token;
                    out_token_1[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUT1_DEST;
                    out_token_1[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUT1_PORT;
                    out_valid_1 <= 1'b1;
                end

                // Set up output 2
                if (NUM_OUTPUTS >= 3) begin
                    out_token_2 <= in_token;
                    out_token_2[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUT2_DEST;
                    out_token_2[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUT2_PORT;
                    out_valid_2 <= 1'b1;
                end

                // Set up output 3
                if (NUM_OUTPUTS >= 4) begin
                    out_token_3 <= in_token;
                    out_token_3[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUT3_DEST;
                    out_token_3[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUT3_PORT;
                    out_valid_3 <= 1'b1;
                end
            end

            // Track accepted outputs
            if (busy) begin
                if (out_valid_0 && out_ready_0) begin
                    out_valid_0 <= 1'b0;
                    accepted[0] <= 1'b1;
                end
                if (out_valid_1 && out_ready_1) begin
                    out_valid_1 <= 1'b0;
                    accepted[1] <= 1'b1;
                end
                if (out_valid_2 && out_ready_2) begin
                    out_valid_2 <= 1'b0;
                    accepted[2] <= 1'b1;
                end
                if (out_valid_3 && out_ready_3) begin
                    out_valid_3 <= 1'b0;
                    accepted[3] <= 1'b1;
                end

                // All done
                if (all_accepted) begin
                    busy <= 1'b0;
                end
            end
        end
    end

endmodule
