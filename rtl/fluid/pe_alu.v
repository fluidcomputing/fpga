// FLUID ALU Processing Element
// Composes: port_collector + alu_core + output_stage
//
// 3-port ALU: operand A (port 0), operand B (port 1), operation (port 2)
// Fires when all 3 ports have valid tokens

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_alu #(
    parameter [15:0] PE_ID       = 16'h1000,
    parameter [15:0] OUTPUT_DEST = `PE_ID_SINK,
    parameter [7:0]  OUTPUT_PORT = 8'd0
)(
    input  wire clk,
    input  wire rst_n,

    // Token input (from router)
    `PE_INPUT_PORTS,

    // Token output (to router)
    output wire [`TOKEN_WIDTH-1:0] out_token,
    output wire                    out_valid,
    input  wire                    out_ready,

    // Debug outputs
    output wire                    dbg_port0_valid,
    output wire                    dbg_port1_valid,
    output wire                    dbg_port2_valid,
    output wire                    dbg_fire
);

    // ========================================================================
    // Port Collector - gathers 3 input tokens
    // ========================================================================

    wire [3*64-1:0] port_values;
    wire [2:0]      port_valid;
    wire [7:0]      meta_req_id;
    wire [7:0]      meta_flags;
    wire [15:0]     meta_seq_id;
    wire            fire_ready;
    wire            fire_ack;

    pe_port_collector #(
        .NUM_PORTS(3),
        .FIRE_POLICY(`FIRE_ALL_PORTS)
    ) collector (
        .clk(clk),
        .rst_n(rst_n),
        .in_token(in_token),
        .in_valid(in_valid),
        .in_ready(in_ready),
        .port_values(port_values),
        .port_valid(port_valid),
        .meta_req_id(meta_req_id),
        .meta_flags(meta_flags),
        .meta_seq_id(meta_seq_id),
        .fire_ready(fire_ready),
        .fire_ack(fire_ack),
        .dbg_any_valid()
    );

    // Extract port values
    wire [63:0] operand_a  = port_values[0*64 +: 64];
    wire [63:0] operand_b  = port_values[1*64 +: 64];
    wire [63:0] operation  = port_values[2*64 +: 64];

    // ========================================================================
    // ALU Core - combinational computation
    // ========================================================================

    wire [63:0] result;
    wire        valid_op;

    pe_alu_core alu_core (
        .operand_a(operand_a),
        .operand_b(operand_b),
        .operation(operation[7:0]),
        .result(result),
        .valid_op(valid_op)
    );

    // ========================================================================
    // Output Stage - packages result into token
    // ========================================================================

    wire output_busy;

    pe_output_stage #(
        .OUTPUT_DEST(OUTPUT_DEST),
        .OUTPUT_PORT(OUTPUT_PORT),
        .OUTPUT_TYPE(`TTYPE_UINT64)
    ) output_stage (
        .clk(clk),
        .rst_n(rst_n),
        .result_value(result),
        .result_valid(fire_ready && !output_busy),
        .result_ack(fire_ack),
        .meta_req_id(meta_req_id),
        .meta_flags(meta_flags),
        .meta_seq_id(meta_seq_id),
        .out_token(out_token),
        .out_valid(out_valid),
        .out_ready(out_ready),
        .busy(output_busy)
    );

    // ========================================================================
    // Debug - sticky signals that latch if ever true
    // ========================================================================

    reg dbg_port0_ever, dbg_port1_ever, dbg_port2_ever, dbg_fire_ever;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dbg_port0_ever <= 1'b0;
            dbg_port1_ever <= 1'b0;
            dbg_port2_ever <= 1'b0;
            dbg_fire_ever  <= 1'b0;
        end else begin
            if (port_valid[0]) dbg_port0_ever <= 1'b1;
            if (port_valid[1]) dbg_port1_ever <= 1'b1;
            if (port_valid[2]) dbg_port2_ever <= 1'b1;
            if (fire_ack)      dbg_fire_ever  <= 1'b1;
        end
    end

    assign dbg_port0_valid = dbg_port0_ever;
    assign dbg_port1_valid = dbg_port1_ever;
    assign dbg_port2_valid = dbg_port2_ever;
    assign dbg_fire        = dbg_fire_ever;

endmodule
