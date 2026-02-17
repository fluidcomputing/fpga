// FLUID PE Port Collector
// Reusable N-port token collection with configurable firing policy
//
// Collects tokens on multiple input ports and signals when ready to fire.
// Supports different firing policies:
//   - FIRE_ALL: Wait until all ports have valid tokens (ALU, Branch)
//   - FIRE_ANY: Fire whenever any port has a token (Sink)
//
// Usage:
//   pe_port_collector #(.NUM_PORTS(3)) collector (
//       .clk(clk), .rst_n(rst_n),
//       .in_token(in_token), .in_valid(in_valid), .in_ready(in_ready),
//       .port_values(port_values), .port_valid(port_valid),
//       .fire(fire), .clear(clear)
//   );

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_port_collector #(
    parameter NUM_PORTS = 3,           // Number of input ports
    parameter FIRE_POLICY = `FIRE_ALL_PORTS  // When to signal ready
)(
    input  wire clk,
    input  wire rst_n,

    // Token input (from router)
    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,

    // Collected port values (active when port_valid[i] is set)
    output wire [NUM_PORTS*64-1:0] port_values,  // Packed 64-bit values
    output wire [NUM_PORTS-1:0]    port_valid,   // Which ports have data

    // Metadata from port 0 (typically preserved for output)
    output wire [7:0]              meta_req_id,
    output wire [7:0]              meta_flags,
    output wire [15:0]             meta_seq_id,

    // Fire control
    output wire                    fire_ready,   // All required ports ready
    input  wire                    fire_ack,     // PE consumed the data

    // Debug
    output wire                    dbg_any_valid
);

    // Port storage registers
    reg [63:0] values [0:NUM_PORTS-1];
    reg [NUM_PORTS-1:0] valid;

    // Metadata storage (from port 0)
    reg [7:0]  saved_req_id;
    reg [7:0]  saved_flags;
    reg [15:0] saved_seq_id;

    // Extract fields from input token
    wire [7:0]  in_port  = `GET_PORT(in_token);
    wire [63:0] in_value = `GET_VALUE(in_token);
    wire [7:0]  in_req_id = `GET_REQ_ID(in_token);
    wire [7:0]  in_flags  = `GET_FLAGS(in_token);
    wire [15:0] in_seq_id = `GET_SEQ_ID(in_token);

    // Port valid check
    wire port_in_range = (in_port < NUM_PORTS);
    wire target_port_empty = port_in_range && !valid[in_port];

    // Accept when target port is empty
    assign in_ready = in_valid && target_port_empty;

    // Fire condition based on policy
    generate
        if (FIRE_POLICY == `FIRE_ALL_PORTS) begin : fire_all
            assign fire_ready = &valid;  // All ports must be valid
        end else if (FIRE_POLICY == `FIRE_ANY_PORT) begin : fire_any
            assign fire_ready = |valid;  // Any port valid triggers fire
        end else begin : fire_default
            assign fire_ready = &valid;  // Default to all
        end
    endgenerate

    // Debug output
    assign dbg_any_valid = |valid;

    // Output packed values
    genvar i;
    generate
        for (i = 0; i < NUM_PORTS; i = i + 1) begin : pack_values
            assign port_values[i*64 +: 64] = values[i];
        end
    endgenerate

    assign port_valid = valid;
    assign meta_req_id = saved_req_id;
    assign meta_flags = saved_flags;
    assign meta_seq_id = saved_seq_id;

    // Port collection logic
    integer p;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid <= {NUM_PORTS{1'b0}};
            saved_req_id <= 8'd0;
            saved_flags <= 8'd0;
            saved_seq_id <= 16'd0;
            for (p = 0; p < NUM_PORTS; p = p + 1) begin
                values[p] <= 64'd0;
            end
        end else begin
            // Accept incoming token
            if (in_valid && in_ready) begin
                values[in_port] <= in_value;
                valid[in_port] <= 1'b1;

                // Save metadata from port 0
                if (in_port == 8'd0) begin
                    saved_req_id <= in_req_id;
                    saved_flags <= in_flags;
                    saved_seq_id <= in_seq_id;
                end
            end

            // Clear ports on fire acknowledgement
            if (fire_ack) begin
                valid <= {NUM_PORTS{1'b0}};
            end
        end
    end

endmodule
