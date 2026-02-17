// FLUID Branch PE - Conditional routing
// Matches emulator branch.rs specification
//
// Routes data token to one of two destinations based on condition:
//   - condition != 0 (true)  -> true_dest:true_port
//   - condition == 0 (false) -> false_dest:false_port
//
// Ports:
//   - Port 0: Condition (u64) - 0 = false, non-zero = true
//   - Port 1: Data (any type) - value to route
//
// Preserves:
//   - Data token's type_tag, value, capability fields
//   - request_id from data token (not condition)

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_branch #(
    parameter [15:0] PE_ID       = 16'h2000,  // This PE's ID
    parameter [15:0] TRUE_DEST   = 16'hFFFF,  // Destination when condition != 0
    parameter [7:0]  TRUE_PORT   = 8'd0,      // Port on true destination
    parameter [15:0] FALSE_DEST  = 16'hFFFF,  // Destination when condition == 0
    parameter [7:0]  FALSE_PORT  = 8'd0       // Port on false destination
)(
    input  wire clk,
    input  wire rst_n,

    // Token input (from router)
    `PE_INPUT_PORTS,

    // Token output (to router)
    `PE_OUTPUT_PORTS,

    // Debug
    output wire        dbg_busy,
    output wire        dbg_fired,
    output wire        dbg_took_true  // Which branch was taken (1=true, 0=false)
);

    // Port storage
    reg [`TOKEN_WIDTH-1:0] cond_token;   // Port 0: condition
    reg [`TOKEN_WIDTH-1:0] data_token;   // Port 1: data to route
    reg cond_valid, data_valid;

    // Output holding register
    reg [`TOKEN_WIDTH-1:0] out_token_reg;
    reg out_valid_reg;

    // Debug state
    reg took_true_reg;
    reg fired_reg;

    // Extract fields from incoming token
    wire [15:0] in_dest = `GET_DEST(in_token);
    wire [7:0]  in_port = `GET_PORT(in_token);

    // Token is for us?
    wire token_for_us = (in_dest == PE_ID);

    // Determine which port can accept
    wire port0_can_accept = !cond_valid && (in_port == 8'd0);
    wire port1_can_accept = !data_valid && (in_port == 8'd1);
    wire can_accept_any = token_for_us && (port0_can_accept || port1_can_accept);

    // Ready when we can accept AND output not backed up
    assign in_ready = can_accept_any && (!out_valid_reg || out_ready);

    // Fire when both ports are ready
    wire fire = cond_valid && data_valid && (!out_valid_reg || out_ready);

    // Extract condition value
    wire [63:0] cond_value = `GET_VALUE(cond_token);
    wire condition_true = (cond_value != 64'd0);

    // Select destination based on condition
    wire [15:0] selected_dest = condition_true ? TRUE_DEST : FALSE_DEST;
    wire [7:0]  selected_port = condition_true ? TRUE_PORT : FALSE_PORT;

    // Extract data token fields to preserve
    wire [7:0]  data_type    = `GET_TYPE(data_token);
    wire [7:0]  data_req_id  = `GET_REQ_ID(data_token);
    wire [63:0] data_value   = `GET_VALUE(data_token);
    // Capability fields (preserve from data token)
    wire [7:0]  data_cap_tag    = data_token[`TOKEN_CAP_TAG_HI:`TOKEN_CAP_TAG_LO];
    wire [7:0]  data_cap_rights = data_token[`TOKEN_CAP_RIGHTS_HI:`TOKEN_CAP_RIGHTS_LO];
    wire [31:0] data_cap_base   = data_token[`TOKEN_CAP_BASE_HI:`TOKEN_CAP_BASE_LO];
    wire [31:0] data_cap_bound  = data_token[`TOKEN_CAP_BOUND_HI:`TOKEN_CAP_BOUND_LO];

    // Output signals
    assign out_token = out_token_reg;
    assign out_valid = out_valid_reg;

    // Debug
    assign dbg_busy = cond_valid || data_valid;
    assign dbg_fired = fired_reg;
    assign dbg_took_true = took_true_reg;

    // Port collection and routing
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cond_valid <= 1'b0;
            data_valid <= 1'b0;
            cond_token <= {`TOKEN_WIDTH{1'b0}};
            data_token <= {`TOKEN_WIDTH{1'b0}};
            out_valid_reg <= 1'b0;
            out_token_reg <= {`TOKEN_WIDTH{1'b0}};
            took_true_reg <= 1'b0;
            fired_reg <= 1'b0;
        end else begin
            // Clear fired flag after one cycle
            fired_reg <= 1'b0;

            // Clear output when accepted
            if (out_valid_reg && out_ready) begin
                out_valid_reg <= 1'b0;
            end

            // Accept incoming token
            if (in_valid && in_ready) begin
                case (in_port)
                    8'd0: begin
                        cond_token <= in_token;
                        cond_valid <= 1'b1;
                    end
                    8'd1: begin
                        data_token <= in_token;
                        data_valid <= 1'b1;
                    end
                endcase
            end

            // Fire: route data based on condition
            if (fire) begin
                // Clear ports
                cond_valid <= 1'b0;
                data_valid <= 1'b0;

                // Build output token (preserving data token's fields)
                out_valid_reg <= 1'b1;
                out_token_reg[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= selected_dest;
                out_token_reg[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= selected_port;
                out_token_reg[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= data_type;
                out_token_reg[`TOKEN_REQ_ID_HI:`TOKEN_REQ_ID_LO] <= data_req_id;
                out_token_reg[`TOKEN_FLAGS_HI:`TOKEN_FLAGS_LO] <= 8'd0;
                out_token_reg[`TOKEN_SEQ_ID_HI:`TOKEN_SEQ_ID_LO] <= 16'd0;
                out_token_reg[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= data_value;
                // Preserve capability fields from data token
                out_token_reg[`TOKEN_CAP_TAG_HI:`TOKEN_CAP_TAG_LO] <= data_cap_tag;
                out_token_reg[`TOKEN_CAP_RIGHTS_HI:`TOKEN_CAP_RIGHTS_LO] <= data_cap_rights;
                out_token_reg[`TOKEN_CAP_BASE_HI:`TOKEN_CAP_BASE_LO] <= data_cap_base;
                out_token_reg[`TOKEN_CAP_BOUND_HI:`TOKEN_CAP_BOUND_LO] <= data_cap_bound;
                out_token_reg[`TOKEN_CAP_RSV_HI:`TOKEN_RSV_LO] <= 48'd0;

                // Debug
                took_true_reg <= condition_true;
                fired_reg <= 1'b1;
            end
        end
    end

endmodule
