// FLUID Token Router
// Simple router for minimal demo: routes to ALU or Sink based on destination
// Uses round-robin arbitration between input sources

`include "token_defs.vh"

module router #(
    parameter [15:0] ALU_PE_ID  = 16'h1000,
    parameter [15:0] SINK_PE_ID = 16'hFFFF
)(
    input  wire clk,
    input  wire rst_n,

    // Input 0: Token ROM/injector
    input  wire [`TOKEN_WIDTH-1:0] in0_token,
    input  wire                    in0_valid,
    output wire                    in0_ready,

    // Input 1: ALU output (feedback)
    input  wire [`TOKEN_WIDTH-1:0] in1_token,
    input  wire                    in1_valid,
    output wire                    in1_ready,

    // Output to ALU
    output reg  [`TOKEN_WIDTH-1:0] alu_token,
    output reg                     alu_valid,
    input  wire                    alu_ready,

    // Output to Sink
    output reg  [`TOKEN_WIDTH-1:0] sink_token,
    output reg                     sink_valid,
    input  wire                    sink_ready,

    // Debug outputs
    output wire                    dbg_route_to_alu,
    output wire                    dbg_route_to_sink,
    output wire                    dbg_token_accepted
);

    // Arbitration: round-robin between inputs
    reg last_select;  // 0 = last selected in0, 1 = last selected in1

    wire select_in0 = in0_valid && (!in1_valid || !last_select);
    wire select_in1 = in1_valid && (!in0_valid || last_select);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            last_select <= 1'b0;
        else if (select_in0 && in0_ready)
            last_select <= 1'b0;
        else if (select_in1 && in1_ready)
            last_select <= 1'b1;
    end

    wire [`TOKEN_WIDTH-1:0] selected_token = select_in0 ? in0_token : in1_token;
    wire selected_valid = select_in0 || select_in1;

    // Extract destination
    wire [15:0] dest = `GET_DEST(selected_token);

    // Route decision
    wire route_to_alu  = (dest == ALU_PE_ID);
    wire route_to_sink = (dest == SINK_PE_ID);

    // Ready signals
    wire can_route_alu  = !alu_valid || alu_ready;
    wire can_route_sink = !sink_valid || sink_ready;

    wire can_accept = selected_valid &&
                      ((route_to_alu && can_route_alu) ||
                       (route_to_sink && can_route_sink));

    assign in0_ready = select_in0 && can_accept;
    assign in1_ready = select_in1 && can_accept;

    // Debug: sticky signals for routing decisions
    reg dbg_ever_route_alu, dbg_ever_route_sink, dbg_ever_accepted;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dbg_ever_route_alu <= 1'b0;
            dbg_ever_route_sink <= 1'b0;
            dbg_ever_accepted <= 1'b0;
        end else begin
            if (can_accept && route_to_alu) dbg_ever_route_alu <= 1'b1;
            if (can_accept && route_to_sink) dbg_ever_route_sink <= 1'b1;
            if (can_accept) dbg_ever_accepted <= 1'b1;
        end
    end
    assign dbg_route_to_alu = dbg_ever_route_alu;
    assign dbg_route_to_sink = dbg_ever_route_sink;
    assign dbg_token_accepted = dbg_ever_accepted;

    // Output to ALU
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            alu_valid <= 1'b0;
            alu_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            if (alu_valid && alu_ready) begin
                alu_valid <= 1'b0;
            end
            if (can_accept && route_to_alu) begin
                alu_valid <= 1'b1;
                alu_token <= selected_token;
            end
        end
    end

    // Output to Sink
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sink_valid <= 1'b0;
            sink_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            if (sink_valid && sink_ready) begin
                sink_valid <= 1'b0;
            end
            if (can_accept && route_to_sink) begin
                sink_valid <= 1'b1;
                sink_token <= selected_token;
            end
        end
    end

endmodule
