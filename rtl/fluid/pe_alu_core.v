// FLUID ALU Core
// Pure combinational ALU logic
//
// Takes operands and operation code, produces result.
// No state, no handshaking - just computation.

`include "token_defs.vh"

module pe_alu_core (
    // Operands
    input  wire [63:0] operand_a,
    input  wire [63:0] operand_b,
    input  wire [7:0]  operation,

    // Result
    output reg  [63:0] result,
    output wire        valid_op  // Operation code is valid
);

    // Check if operation is known
    assign valid_op = (operation <= `ALU_OP_MODU);

    // Combinational ALU
    always @(*) begin
        case (operation)
            `ALU_OP_ADD:  result = operand_a + operand_b;
            `ALU_OP_SUB:  result = operand_a - operand_b;
            `ALU_OP_AND:  result = operand_a & operand_b;
            `ALU_OP_OR:   result = operand_a | operand_b;
            `ALU_OP_XOR:  result = operand_a ^ operand_b;
            `ALU_OP_SHL:  result = operand_a << operand_b[5:0];
            `ALU_OP_SHR:  result = operand_a >> operand_b[5:0];
            `ALU_OP_SRA:  result = $signed(operand_a) >>> operand_b[5:0];
            `ALU_OP_EQ:   result = (operand_a == operand_b) ? 64'd1 : 64'd0;
            `ALU_OP_NE:   result = (operand_a != operand_b) ? 64'd1 : 64'd0;
            `ALU_OP_LT:   result = ($signed(operand_a) < $signed(operand_b)) ? 64'd1 : 64'd0;
            `ALU_OP_LTU:  result = (operand_a < operand_b) ? 64'd1 : 64'd0;
            `ALU_OP_GE:   result = ($signed(operand_a) >= $signed(operand_b)) ? 64'd1 : 64'd0;
            `ALU_OP_GEU:  result = (operand_a >= operand_b) ? 64'd1 : 64'd0;
            `ALU_OP_MUL:  result = operand_a * operand_b;
            // DIV/MOD - simplified (real impl would need multi-cycle)
            `ALU_OP_DIV:  result = (operand_b != 0) ? $signed(operand_a) / $signed(operand_b) : 64'd0;
            `ALU_OP_DIVU: result = (operand_b != 0) ? operand_a / operand_b : 64'd0;
            `ALU_OP_MOD:  result = (operand_b != 0) ? $signed(operand_a) % $signed(operand_b) : 64'd0;
            `ALU_OP_MODU: result = (operand_b != 0) ? operand_a % operand_b : 64'd0;
            default:      result = 64'd0;
        endcase
    end

endmodule
