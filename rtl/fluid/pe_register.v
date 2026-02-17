// FLUID Register PE - Small mutable state storage
// Dual-mode protocol matching emulator register.rs
//
// Mode 1: Single-Token Protocol
//   - flags bit 0: 0=READ, 1=WRITE
//   - sequence_id: Register index (0-255)
//   - value: Data (for WRITE, ignored for READ)
//   - Fires when only port 0 has a token
//
// Mode 2: 3-Port Protocol
//   - Port 0: Register index (value field)
//   - Port 1: Data value (for WRITE)
//   - Port 2: Operation (0=READ, 1=WRITE)
//   - Fires when all 3 ports have tokens
//
// 3-port mode has priority (checked first)

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_register #(
    parameter [15:0] PE_ID       = 16'h4000,  // This PE's ID
    parameter        NUM_REGS    = 4,         // Number of registers
    parameter [15:0] OUTPUT_DEST = `PE_SINK,  // Where to send output
    parameter [7:0]  OUTPUT_PORT = 8'd0,      // Port on destination
    parameter        EMIT_ON_WRITE = 1        // Emit token on WRITE (1=yes, 0=no)
)(
    input  wire clk,
    input  wire rst_n,

    // Token input (from router)
    `PE_INPUT_PORTS,

    // Token output (to router)
    `PE_OUTPUT_PORTS,

    // Debug
    output wire        dbg_busy,
    output wire [63:0] dbg_reg0   // Expose reg[0] for debug
);

    // Register operations
    localparam OP_READ  = 1'b0;
    localparam OP_WRITE = 1'b1;

    // Port storage
    reg [`TOKEN_WIDTH-1:0] port0_token;
    reg [`TOKEN_WIDTH-1:0] port1_token;
    reg [`TOKEN_WIDTH-1:0] port2_token;
    reg port0_valid, port1_valid, port2_valid;

    // Register file
    reg [63:0] registers [0:NUM_REGS-1];

    // Output holding register
    reg [`TOKEN_WIDTH-1:0] out_token_reg;
    reg out_valid_reg;

    // Extract fields from incoming token
    wire [15:0] in_dest  = `GET_DEST(in_token);
    wire [7:0]  in_port  = `GET_PORT(in_token);
    wire [63:0] in_value = `GET_VALUE(in_token);

    // Token is for us?
    wire token_for_us = (in_dest == PE_ID);

    // Determine which port can accept
    wire port0_can_accept = !port0_valid && (in_port == 8'd0);
    wire port1_can_accept = !port1_valid && (in_port == 8'd1);
    wire port2_can_accept = !port2_valid && (in_port == 8'd2);
    wire can_accept_any = token_for_us && (port0_can_accept || port1_can_accept || port2_can_accept);

    // Ready when we can accept AND output not backed up
    assign in_ready = can_accept_any && (!out_valid_reg || out_ready);

    // Fire conditions
    wire fire_3port = port0_valid && port1_valid && port2_valid;
    wire fire_single = port0_valid && !port1_valid && !port2_valid;
    wire fire = fire_3port || fire_single;

    // Extract operation parameters based on mode
    // 3-port mode: port0=index, port1=data, port2=op
    // Single mode: flags bit 0 = op, sequence_id = index, value = data
    wire [7:0]  port0_flags  = `GET_FLAGS(port0_token);
    wire [15:0] port0_seq_id = `GET_SEQ_ID(port0_token);
    wire [63:0] port0_value  = `GET_VALUE(port0_token);
    wire [63:0] port1_value  = `GET_VALUE(port1_token);
    wire [63:0] port2_value  = `GET_VALUE(port2_token);
    wire [7:0]  port0_req_id = `GET_REQ_ID(port0_token);
    wire [7:0]  port2_req_id = `GET_REQ_ID(port2_token);

    // Select index, data, and operation based on mode
    wire [7:0] reg_index = fire_3port ? port0_value[7:0] : port0_seq_id[7:0];
    wire [63:0] write_data = fire_3port ? port1_value : port0_value;
    wire operation = fire_3port ? port2_value[0] : port0_flags[0];

    // Bounds check
    wire index_valid = (reg_index < NUM_REGS);

    // Read result (combinational)
    wire [63:0] read_result = index_valid ? registers[reg_index] : 64'd0;

    // Output signals
    assign out_token = out_token_reg;
    assign out_valid = out_valid_reg;

    // Debug
    assign dbg_busy = port0_valid || port1_valid || port2_valid;
    assign dbg_reg0 = registers[0];

    // Port collection and execution
    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            port0_valid <= 1'b0;
            port1_valid <= 1'b0;
            port2_valid <= 1'b0;
            port0_token <= {`TOKEN_WIDTH{1'b0}};
            port1_token <= {`TOKEN_WIDTH{1'b0}};
            port2_token <= {`TOKEN_WIDTH{1'b0}};
            out_valid_reg <= 1'b0;
            out_token_reg <= {`TOKEN_WIDTH{1'b0}};
            for (i = 0; i < NUM_REGS; i = i + 1) begin
                registers[i] <= 64'd0;
            end
        end else begin
            // Clear output when accepted
            if (out_valid_reg && out_ready) begin
                out_valid_reg <= 1'b0;
            end

            // Accept incoming token
            if (in_valid && in_ready) begin
                case (in_port)
                    8'd0: begin
                        port0_token <= in_token;
                        port0_valid <= 1'b1;
                    end
                    8'd1: begin
                        port1_token <= in_token;
                        port1_valid <= 1'b1;
                    end
                    8'd2: begin
                        port2_token <= in_token;
                        port2_valid <= 1'b1;
                    end
                endcase
            end

            // Fire and execute
            if (fire && (!out_valid_reg || out_ready)) begin
                // Clear ports
                port0_valid <= 1'b0;
                port1_valid <= 1'b0;
                port2_valid <= 1'b0;

                if (index_valid) begin
                    if (operation == OP_WRITE) begin
                        // WRITE: store value
                        registers[reg_index] <= write_data;

                        // Emit output if configured
                        if (EMIT_ON_WRITE) begin
                            out_valid_reg <= 1'b1;
                            out_token_reg[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUTPUT_DEST;
                            out_token_reg[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUTPUT_PORT;
                            out_token_reg[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                            out_token_reg[`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] <= fire_3port ? port2_req_id : port0_req_id;
                            out_token_reg[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'h01;  // WRITE flag
                            out_token_reg[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= port0_seq_id;
                            out_token_reg[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= write_data;
                            out_token_reg[`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] <= 128'd0;
                        end
                    end else begin
                        // READ: output current value
                        out_valid_reg <= 1'b1;
                        out_token_reg[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUTPUT_DEST;
                        out_token_reg[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUTPUT_PORT;
                        out_token_reg[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                        out_token_reg[`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] <= fire_3port ? port2_req_id : port0_req_id;
                        out_token_reg[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'h00;  // READ flag
                        out_token_reg[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= port0_seq_id;
                        out_token_reg[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= read_result;
                        out_token_reg[`TOKEN_CAP_TAG_HI:`TOKEN_RSV_LO] <= 128'd0;
                    end
                end
            end
        end
    end

endmodule
