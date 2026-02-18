// FLUID Multi-Port Token Router
// 8 inputs, 4 outputs with round-robin arbitration
// Routes based on token destination field

`include "token_defs.vh"

module router_multi #(
    parameter [15:0] DEST0_ID = 16'h1000,
    parameter [15:0] DEST1_ID = 16'hFFFF,
    parameter [15:0] DEST2_ID = 16'hFFFF,
    parameter [15:0] DEST3_ID = 16'hFFFF
)(
    input  wire clk,
    input  wire rst_n,

    // 8 inputs
    input  wire [`TOKEN_WIDTH-1:0] in0_token,
    input  wire                    in0_valid,
    output wire                    in0_ready,

    input  wire [`TOKEN_WIDTH-1:0] in1_token,
    input  wire                    in1_valid,
    output wire                    in1_ready,

    input  wire [`TOKEN_WIDTH-1:0] in2_token,
    input  wire                    in2_valid,
    output wire                    in2_ready,

    input  wire [`TOKEN_WIDTH-1:0] in3_token,
    input  wire                    in3_valid,
    output wire                    in3_ready,

    input  wire [`TOKEN_WIDTH-1:0] in4_token,
    input  wire                    in4_valid,
    output wire                    in4_ready,

    input  wire [`TOKEN_WIDTH-1:0] in5_token,
    input  wire                    in5_valid,
    output wire                    in5_ready,

    input  wire [`TOKEN_WIDTH-1:0] in6_token,
    input  wire                    in6_valid,
    output wire                    in6_ready,

    input  wire [`TOKEN_WIDTH-1:0] in7_token,
    input  wire                    in7_valid,
    output wire                    in7_ready,

    // 4 outputs
    output reg  [`TOKEN_WIDTH-1:0] out0_token,
    output reg                     out0_valid,
    input  wire                    out0_ready,

    output reg  [`TOKEN_WIDTH-1:0] out1_token,
    output reg                     out1_valid,
    input  wire                    out1_ready,

    output reg  [`TOKEN_WIDTH-1:0] out2_token,
    output reg                     out2_valid,
    input  wire                    out2_ready,

    output reg  [`TOKEN_WIDTH-1:0] out3_token,
    output reg                     out3_valid,
    input  wire                    out3_ready
);

    // Round-robin arbitration state
    reg [2:0] last_select;

    // Valid inputs
    wire [7:0] valid_inputs = {in7_valid, in6_valid, in5_valid, in4_valid,
                               in3_valid, in2_valid, in1_valid, in0_valid};

    // Round-robin selection
    reg [2:0] selected;
    reg select_valid;

    always @(*) begin
        selected = 3'd0;
        select_valid = 1'b0;

        // Round-robin starting from last_select + 1
        if (valid_inputs[(last_select + 1) % 8]) begin
            selected = (last_select + 1) % 8;
            select_valid = 1'b1;
        end else if (valid_inputs[(last_select + 2) % 8]) begin
            selected = (last_select + 2) % 8;
            select_valid = 1'b1;
        end else if (valid_inputs[(last_select + 3) % 8]) begin
            selected = (last_select + 3) % 8;
            select_valid = 1'b1;
        end else if (valid_inputs[(last_select + 4) % 8]) begin
            selected = (last_select + 4) % 8;
            select_valid = 1'b1;
        end else if (valid_inputs[(last_select + 5) % 8]) begin
            selected = (last_select + 5) % 8;
            select_valid = 1'b1;
        end else if (valid_inputs[(last_select + 6) % 8]) begin
            selected = (last_select + 6) % 8;
            select_valid = 1'b1;
        end else if (valid_inputs[(last_select + 7) % 8]) begin
            selected = (last_select + 7) % 8;
            select_valid = 1'b1;
        end else if (valid_inputs[last_select]) begin
            selected = last_select;
            select_valid = 1'b1;
        end
    end

    // Selected token
    wire [`TOKEN_WIDTH-1:0] selected_token =
        (selected == 3'd0) ? in0_token :
        (selected == 3'd1) ? in1_token :
        (selected == 3'd2) ? in2_token :
        (selected == 3'd3) ? in3_token :
        (selected == 3'd4) ? in4_token :
        (selected == 3'd5) ? in5_token :
        (selected == 3'd6) ? in6_token :
                             in7_token;

    // Destination
    wire [15:0] dest = `GET_DEST(selected_token);

    // Route decision
    wire route_to_0 = (dest == DEST0_ID);
    wire route_to_1 = (dest == DEST1_ID);
    wire route_to_2 = (dest == DEST2_ID);
    wire route_to_3 = (dest == DEST3_ID);

    // Output availability
    wire can_route_0 = !out0_valid || out0_ready;
    wire can_route_1 = !out1_valid || out1_ready;
    wire can_route_2 = !out2_valid || out2_ready;
    wire can_route_3 = !out3_valid || out3_ready;

    wire can_accept = select_valid &&
                      ((route_to_0 && can_route_0) ||
                       (route_to_1 && can_route_1) ||
                       (route_to_2 && can_route_2) ||
                       (route_to_3 && can_route_3));

    // Ready signals
    assign in0_ready = (selected == 3'd0) && can_accept;
    assign in1_ready = (selected == 3'd1) && can_accept;
    assign in2_ready = (selected == 3'd2) && can_accept;
    assign in3_ready = (selected == 3'd3) && can_accept;
    assign in4_ready = (selected == 3'd4) && can_accept;
    assign in5_ready = (selected == 3'd5) && can_accept;
    assign in6_ready = (selected == 3'd6) && can_accept;
    assign in7_ready = (selected == 3'd7) && can_accept;

    // Update arbitration state
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            last_select <= 3'd0;
        end else if (can_accept) begin
            last_select <= selected;
        end
    end

    // Output 0
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out0_valid <= 1'b0;
            out0_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            if (out0_valid && out0_ready)
                out0_valid <= 1'b0;
            if (can_accept && route_to_0) begin
                out0_valid <= 1'b1;
                out0_token <= selected_token;
            end
        end
    end

    // Output 1
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out1_valid <= 1'b0;
            out1_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            if (out1_valid && out1_ready)
                out1_valid <= 1'b0;
            if (can_accept && route_to_1) begin
                out1_valid <= 1'b1;
                out1_token <= selected_token;
            end
        end
    end

    // Output 2
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out2_valid <= 1'b0;
            out2_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            if (out2_valid && out2_ready)
                out2_valid <= 1'b0;
            if (can_accept && route_to_2) begin
                out2_valid <= 1'b1;
                out2_token <= selected_token;
            end
        end
    end

    // Output 3
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out3_valid <= 1'b0;
            out3_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            if (out3_valid && out3_ready)
                out3_valid <= 1'b0;
            if (can_accept && route_to_3) begin
                out3_valid <= 1'b1;
                out3_token <= selected_token;
            end
        end
    end

endmodule
