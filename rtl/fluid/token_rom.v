// FLUID Token ROM
// Preloaded initial tokens for test programs
// Injects tokens one per cycle after start signal

`include "token_defs.vh"

module token_rom #(
    parameter NUM_TOKENS = 3
)(
    input  wire clk,
    input  wire rst_n,
    input  wire start,          // Pulse to begin injection

    // Output token interface
    output reg  [`TOKEN_WIDTH-1:0] out_token,
    output reg                     out_valid,
    input  wire                    out_ready,

    // Status
    output wire                    done,
    output wire [3:0]              token_idx
);

    // Token storage (hardcoded for add.json: 2 + 3 = 5)
    // Token format: dest[255:240], port[239:232], type[231:224], req_id[223:216],
    //               flags[215:208], seq_id[207:192], value[191:128], ...rest zeros

    // Token 0: Operand A = 2 -> ALU port 0
    // dest=0x1000, port=0, type=0x02(Uint64), value=2
    localparam [`TOKEN_WIDTH-1:0] TOKEN_0 = {
        16'h1000,   // destination: ALU
        8'h00,      // port: 0 (operand A)
        8'h02,      // type: Uint64
        8'h00,      // request_id
        8'h00,      // flags
        16'h0000,   // sequence_id
        64'h0000_0000_0000_0002,  // value: 2
        128'h0      // capability + reserved (zeros)
    };

    // Token 1: Operand B = 3 -> ALU port 1
    localparam [`TOKEN_WIDTH-1:0] TOKEN_1 = {
        16'h1000,   // destination: ALU
        8'h01,      // port: 1 (operand B)
        8'h02,      // type: Uint64
        8'h00,      // request_id
        8'h00,      // flags
        16'h0000,   // sequence_id
        64'h0000_0000_0000_0003,  // value: 3
        128'h0      // capability + reserved
    };

    // Token 2: Operation = ADD (0) -> ALU port 2
    localparam [`TOKEN_WIDTH-1:0] TOKEN_2 = {
        16'h1000,   // destination: ALU
        8'h02,      // port: 2 (operation)
        8'h02,      // type: Uint64
        8'h00,      // request_id
        8'h00,      // flags
        16'h0000,   // sequence_id
        64'h0000_0000_0000_0000,  // value: 0 (OP_ADD)
        128'h0      // capability + reserved
    };

    // State machine
    localparam S_IDLE = 2'd0;
    localparam S_INJECT = 2'd1;
    localparam S_DONE = 2'd2;

    reg [1:0] state;
    reg [3:0] idx;

    assign done = (state == S_DONE);
    assign token_idx = idx;

    // Token selection
    reg [`TOKEN_WIDTH-1:0] current_token;
    always @(*) begin
        case (idx)
            4'd0: current_token = TOKEN_0;
            4'd1: current_token = TOKEN_1;
            4'd2: current_token = TOKEN_2;
            default: current_token = {`TOKEN_WIDTH{1'b0}};
        endcase
    end

    // State machine
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            idx <= 4'd0;
            out_valid <= 1'b0;
            out_token <= {`TOKEN_WIDTH{1'b0}};
        end else begin
            case (state)
                S_IDLE: begin
                    if (start) begin
                        state <= S_INJECT;
                        idx <= 4'd0;
                        out_valid <= 1'b1;
                        out_token <= TOKEN_0;
                    end
                end

                S_INJECT: begin
                    if (out_valid && out_ready) begin
                        if (idx >= NUM_TOKENS - 1) begin
                            state <= S_DONE;
                            out_valid <= 1'b0;
                        end else begin
                            idx <= idx + 1;
                            out_token <= (idx == 4'd0) ? TOKEN_1 :
                                         (idx == 4'd1) ? TOKEN_2 :
                                         {`TOKEN_WIDTH{1'b0}};
                        end
                    end
                end

                S_DONE: begin
                    out_valid <= 1'b0;
                    // Stay in done state
                end
            endcase
        end
    end

endmodule
