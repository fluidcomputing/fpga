// FLUID ALU Processing Element
// 3-port ALU: operand A (port 0), operand B (port 1), operation (port 2)
// Fires when all 3 ports have valid tokens

`include "token_defs.vh"

module pe_alu #(
    parameter [15:0] PE_ID      = 16'h1000,  // This PE's ID
    parameter [15:0] OUTPUT_DEST = 16'hFFFF, // Output destination (default: Sink)
    parameter [7:0]  OUTPUT_PORT = 8'd0      // Output port on destination
)(
    input  wire clk,
    input  wire rst_n,

    // Input token interface (from router)
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,

    // Output token interface (to router)
    output reg  [`TOKEN_WIDTH-1:0] out_token,
    output reg                     out_valid,
    input  wire                    out_ready,

    // Debug outputs
    output wire                    dbg_port0_valid,
    output wire                    dbg_port1_valid,
    output wire                    dbg_port2_valid,
    output wire                    dbg_fire
);

    // Port registers
    reg [63:0] port0_value;  // Operand A
    reg [63:0] port1_value;  // Operand B
    reg [63:0] port2_value;  // Operation code
    reg        port0_valid;
    reg        port1_valid;
    reg        port2_valid;

    // Preserve metadata from operand A for output
    reg [7:0]  saved_req_id;
    reg [7:0]  saved_flags;
    reg [15:0] saved_seq_id;

    // Extract fields from input token
    wire [15:0] in_dest  = `GET_DEST(in_token);
    wire [7:0]  in_port  = `GET_PORT(in_token);
    wire [63:0] in_value = `GET_VALUE(in_token);
    wire [7:0]  in_req_id = `GET_REQ_ID(in_token);
    wire [7:0]  in_flags  = `GET_FLAGS(in_token);
    wire [15:0] in_seq_id = `GET_SEQ_ID(in_token);

    // Ready to accept when target port is available
    // Router already ensures only our tokens arrive, no need to check dest
    wire port_available = (in_port == 8'd0) ? !port0_valid :
                          (in_port == 8'd1) ? !port1_valid :
                          (in_port == 8'd2) ? !port2_valid : 1'b0;
    assign in_ready = port_available;

    // Fire condition: all 3 ports have valid data
    wire fire = port0_valid && port1_valid && port2_valid && (!out_valid || out_ready);

    // Debug outputs - STICKY (latch if ever true)
    reg dbg_port0_ever, dbg_port1_ever, dbg_port2_ever, dbg_fire_ever;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dbg_port0_ever <= 1'b0;
            dbg_port1_ever <= 1'b0;
            dbg_port2_ever <= 1'b0;
            dbg_fire_ever <= 1'b0;
        end else begin
            if (port0_valid) dbg_port0_ever <= 1'b1;
            if (port1_valid) dbg_port1_ever <= 1'b1;
            if (port2_valid) dbg_port2_ever <= 1'b1;
            if (fire) dbg_fire_ever <= 1'b1;
        end
    end
    assign dbg_port0_valid = dbg_port0_ever;
    assign dbg_port1_valid = dbg_port1_ever;
    assign dbg_port2_valid = dbg_port2_ever;
    assign dbg_fire = dbg_fire_ever;

    // ALU computation
    reg [63:0] result;
    wire [7:0] op = port2_value[7:0];

    always @(*) begin
        case (op)
            `ALU_OP_ADD:  result = port0_value + port1_value;
            `ALU_OP_SUB:  result = port0_value - port1_value;
            `ALU_OP_AND:  result = port0_value & port1_value;
            `ALU_OP_OR:   result = port0_value | port1_value;
            `ALU_OP_XOR:  result = port0_value ^ port1_value;
            `ALU_OP_SHL:  result = port0_value << port1_value[5:0];
            `ALU_OP_SHR:  result = port0_value >> port1_value[5:0];
            `ALU_OP_SRA:  result = $signed(port0_value) >>> port1_value[5:0];
            `ALU_OP_EQ:   result = (port0_value == port1_value) ? 64'd1 : 64'd0;
            `ALU_OP_NE:   result = (port0_value != port1_value) ? 64'd1 : 64'd0;
            `ALU_OP_LT:   result = ($signed(port0_value) < $signed(port1_value)) ? 64'd1 : 64'd0;
            `ALU_OP_LTU:  result = (port0_value < port1_value) ? 64'd1 : 64'd0;
            `ALU_OP_GE:   result = ($signed(port0_value) >= $signed(port1_value)) ? 64'd1 : 64'd0;
            `ALU_OP_GEU:  result = (port0_value >= port1_value) ? 64'd1 : 64'd0;
            `ALU_OP_MUL:  result = port0_value * port1_value;
            // DIV/MOD omitted for now (complex, use DSP)
            default:      result = 64'd0;
        endcase
    end

    // Port input logic
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            port0_valid <= 1'b0;
            port1_valid <= 1'b0;
            port2_valid <= 1'b0;
            port0_value <= 64'd0;
            port1_value <= 64'd0;
            port2_value <= 64'd0;
            saved_req_id <= 8'd0;
            saved_flags <= 8'd0;
            saved_seq_id <= 16'd0;
        end else begin
            // Accept input tokens
            if (in_valid && in_ready) begin
                case (in_port)
                    8'd0: begin
                        port0_value <= in_value;
                        port0_valid <= 1'b1;
                        // Save metadata from operand A
                        saved_req_id <= in_req_id;
                        saved_flags <= in_flags;
                        saved_seq_id <= in_seq_id;
                    end
                    8'd1: begin
                        port1_value <= in_value;
                        port1_valid <= 1'b1;
                    end
                    8'd2: begin
                        port2_value <= in_value;
                        port2_valid <= 1'b1;
                    end
                endcase
            end

            // Clear ports on fire
            if (fire) begin
                port0_valid <= 1'b0;
                port1_valid <= 1'b0;
                port2_valid <= 1'b0;
            end
        end
    end

    // Output token generation
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            out_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
            end

            if (fire) begin
                out_valid <= 1'b1;
                // Build output token
                out_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUTPUT_DEST;
                out_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUTPUT_PORT;
                out_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                out_token[`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] <= saved_req_id;
                out_token[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= saved_flags;
                out_token[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= saved_seq_id;
                out_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= result;
                // Clear capability and reserved fields
                out_token[`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] <= 128'd0;
            end
        end
    end

endmodule
