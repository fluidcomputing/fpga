// Capability-Enforcing Wrapper around Canonical fpga/rtl/fluid/pe_fork.v
//
// Preserves the exact unmodified fpga/rtl/fluid/pe_fork.v core while:
//   1. Validating the incoming token's hardware-minted capability (`fluid_cap_check`)
//   2. Propagating the 1-bit hardware provenance tag (`in_cap_sealed` -> `out_cap_sealed_*`)
//   3. Routing any forged/unauthorized token directly to PE_SINK as TTYPE_ERROR
//      (on output 0, while blocking fan-out to outputs 1..3!)
//   4. Optional `MERGE_OUT = 1` mode serializes `pe_fork`'s 2..4 parallel output ports onto
//      `out_token_0` (1 cycle per clone; only the 24-bit {dest, port} header differs!),
//      shrinking router fan-in without affecting downstream PE parallelism.

`include "fluid_cap_defs.vh"
`include "pe_interface.vh"

module pe_fork_cap #(
    parameter [15:0] PE_ID       = 16'h6000,
    parameter        NUM_OUTPUTS = 2,
    parameter [15:0] OUT0_DEST   = `PE_SINK,
    parameter [7:0]  OUT0_PORT   = 8'd0,
    parameter [15:0] OUT1_DEST   = `PE_SINK,
    parameter [7:0]  OUT1_PORT   = 8'd0,
    parameter [15:0] OUT2_DEST   = `PE_SINK,
    parameter [7:0]  OUT2_PORT   = 8'd0,
    parameter [15:0] OUT3_DEST   = `PE_SINK,
    parameter [7:0]  OUT3_PORT   = 8'd0,
    parameter        ENFORCE_CAP = 1,
    parameter        MERGE_OUT   = 0,
    parameter        PASS_PORT   = 0
)(
    input  wire clk,
    input  wire rst_n,

    input  wire [`TOKEN_WIDTH-1:0] in_token,
    input  wire                    in_valid,
    output wire                    in_ready,
    input  wire                    in_cap_sealed,

    output wire [`TOKEN_WIDTH-1:0] out_token_0,
    output wire                    out_valid_0,
    input  wire                    out_ready_0,
    output wire                    out_cap_sealed_0,

    output wire [`TOKEN_WIDTH-1:0] out_token_1,
    output wire                    out_valid_1,
    input  wire                    out_ready_1,
    output wire                    out_cap_sealed_1,

    output wire [`TOKEN_WIDTH-1:0] out_token_2,
    output wire                    out_valid_2,
    input  wire                    out_ready_2,
    output wire                    out_cap_sealed_2,

    output wire [`TOKEN_WIDTH-1:0] out_token_3,
    output wire                    out_valid_3,
    input  wire                    out_ready_3,
    output wire                    out_cap_sealed_3,

    output wire dbg_busy,
    output wire dbg_cap_err
);

    wire        cap_ok;
    wire [63:0] cap_err_code;

    fluid_cap_check #(.ENFORCE_CAP(ENFORCE_CAP), .CHECK_BOUNDS(0)) u_cap (
        .tok         (in_token),
        .cap_sealed  (in_cap_sealed),
        .req_rights  (`CAP_RIGHT_EXEC),
        .check_bounds(1'b0),
        .req_base    (32'd0),
        .req_len     (32'd0),
        .cap_ok      (cap_ok),
        .err_code    (cap_err_code)
    );

    reg         err_valid;
    reg [7:0]   err_req_id;
    reg [7:0]   err_flags;
    reg [3:0]   err_code_r;
    reg         err_sticky;
    reg         held_sealed;
    reg [2:0]   held_port;

    // Upper 128b error header/payload; lower 128b passes f_tok_0[127:0] directly (-256 LUTs, -32 FFs across 2 forks!)
    wire [127:0] err_hi = {
        `PE_SINK,            // [255:240]
        8'd0,                // [239:232]
        `TTYPE_ERROR,        // [231:224]
        err_req_id,          // [223:216]
        err_flags,           // [215:208]
        16'd0,               // [207:192]
        {60'd0, err_code_r}  // [191:128]
    };

    wire                    fork_in_ready;
    wire [`TOKEN_WIDTH-1:0] f_tok_0, f_tok_1, f_tok_2, f_tok_3;
    wire                    f_val_0, f_val_1, f_val_2, f_val_3;
    wire                    f_rdy_0, f_rdy_1, f_rdy_2, f_rdy_3;
    wire                    fork_busy;

    pe_fork #(
        .PE_ID      (PE_ID),
        .NUM_OUTPUTS(NUM_OUTPUTS),
        .OUT0_DEST  (OUT0_DEST),
        .OUT0_PORT  (OUT0_PORT),
        .OUT1_DEST  (OUT1_DEST),
        .OUT1_PORT  (OUT1_PORT),
        .OUT2_DEST  (OUT2_DEST),
        .OUT2_PORT  (OUT2_PORT),
        .OUT3_DEST  (OUT3_DEST),
        .OUT3_PORT  (OUT3_PORT)
    ) u_core (
        .clk        (clk),
        .rst_n      (rst_n),
        .in_token   (in_token),
        .in_valid   (in_valid && cap_ok && !err_valid),
        .in_ready   (fork_in_ready),
        .out_token_0(f_tok_0),
        .out_valid_0(f_val_0),
        .out_ready_0(f_rdy_0),
        .out_token_1(f_tok_1),
        .out_valid_1(f_val_1),
        .out_ready_1(f_rdy_1),
        .out_token_2(f_tok_2),
        .out_valid_2(f_val_2),
        .out_ready_2(f_rdy_2),
        .out_token_3(f_tok_3),
        .out_valid_3(f_val_3),
        .out_ready_3(f_rdy_3),
        .dbg_busy   (fork_busy)
    );

    generate
        if (MERGE_OUT == 0) begin : g_sep
            assign f_rdy_0          = out_ready_0 && !err_valid;
            assign f_rdy_1          = out_ready_1;
            assign f_rdy_2          = out_ready_2;
            assign f_rdy_3          = out_ready_3;
            assign out_token_0      = {err_valid ? err_hi : f_tok_0[255:128], f_tok_0[127:0]};
            assign out_valid_0      = err_valid ? 1'b1    : f_val_0;
            assign out_cap_sealed_0 = err_valid ? 1'b0    : held_sealed;
            // Share identical payload/cap bits [231:0] with f_tok_0 so Gowin prunes duplicate out_token_1..3 FFs!
            assign out_token_1      = {f_tok_1[255:232], f_tok_0[231:0]};
            assign out_valid_1      = f_val_1;
            assign out_cap_sealed_1 = held_sealed;
            assign out_token_2      = {f_tok_2[255:232], f_tok_0[231:0]};
            assign out_valid_2      = f_val_2;
            assign out_cap_sealed_2 = held_sealed;
            assign out_token_3      = {f_tok_3[255:232], f_tok_0[231:0]};
            assign out_valid_3      = f_val_3;
            assign out_cap_sealed_3 = held_sealed;
        end else begin : g_merge
            // Priority-drain fork outputs 0 -> 1 -> 2 -> 3 onto out_token_0.
            // Note: f_tok_0..3 share identical [231:0] payload/cap! Only [255:232] differs!
            wire sel0 = f_val_0;
            wire sel1 = !f_val_0 && f_val_1;
            wire sel2 = !f_val_0 && !f_val_1 && f_val_2;
            wire sel3 = !f_val_0 && !f_val_1 && !f_val_2 && f_val_3;
            wire any_f = f_val_0 || f_val_1 || f_val_2 || f_val_3;

            wire [7:0]  p_ov0 = PASS_PORT ? {5'd0, held_port} : f_tok_0[239:232];
            wire [7:0]  p_ov1 = PASS_PORT ? {5'd0, held_port} : f_tok_1[239:232];
            wire [23:0] m_hdr = sel0 ? {f_tok_0[255:240], p_ov0} :
                                sel1 ? {f_tok_1[255:240], p_ov1} :
                                sel2 ? f_tok_2[255:232] :
                                       f_tok_3[255:232];
            wire [`TOKEN_WIDTH-1:0] m_tok = {m_hdr, f_tok_0[231:0]};

            assign f_rdy_0          = !err_valid && out_ready_0 && sel0;
            assign f_rdy_1          = !err_valid && out_ready_0 && sel1;
            assign f_rdy_2          = !err_valid && out_ready_0 && sel2;
            assign f_rdy_3          = !err_valid && out_ready_0 && sel3;
            assign out_token_0      = {err_valid ? err_hi : {m_hdr, f_tok_0[231:128]}, f_tok_0[127:0]};
            assign out_valid_0      = err_valid ? 1'b1    : any_f;
            assign out_cap_sealed_0 = err_valid ? 1'b0    : held_sealed;

            assign out_token_1      = {`TOKEN_WIDTH{1'b0}};
            assign out_valid_1      = 1'b0;
            assign out_cap_sealed_1 = 1'b0;
            assign out_token_2      = {`TOKEN_WIDTH{1'b0}};
            assign out_valid_2      = 1'b0;
            assign out_cap_sealed_2 = 1'b0;
            assign out_token_3      = {`TOKEN_WIDTH{1'b0}};
            assign out_valid_3      = 1'b0;
            assign out_cap_sealed_3 = 1'b0;
        end
    endgenerate

    assign in_ready    = !err_valid && fork_in_ready;
    assign dbg_busy    = fork_busy || err_valid;
    assign dbg_cap_err = err_sticky;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            err_valid      <= 1'b0;
            err_req_id     <= 8'd0;
            err_flags      <= 8'd0;
            err_code_r     <= 4'd0;
            err_sticky     <= 1'b0;
            held_sealed    <= 1'b0;
            held_port      <= 3'd0;
        end else begin
            if (err_valid && out_ready_0) begin
                err_valid <= 1'b0;
            end
            if (in_valid && in_ready) begin
                if (cap_ok) begin
                    held_sealed <= in_cap_sealed;
                    held_port   <= in_token[`TOKEN_PORT_LO + 2 : `TOKEN_PORT_LO];
                end else begin
                    err_sticky     <= 1'b1;
                    err_valid      <= 1'b1;
                    err_req_id     <= `GET_REQ_ID(in_token);
                    err_flags      <= `GET_FLAGS(in_token);
                    err_code_r     <= cap_err_code[3:0];
                end
            end
        end
    end

endmodule
