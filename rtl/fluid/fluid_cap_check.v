// Canonical FLUID Hardware Capability Verifier (fluid_cap_check)
//
// Instantiated inside EVERY FLUID Processing Element (embed, fork, rmsnorm,
// matmul, rope, attn, swiglu, vec_add, link, sd_io).
//
// Enforces hardware-minted capabilities (blocks self-certification & blind guessing):
//   1. Hardware provenance seal (`cap_sealed == 1'b1`)
//   2. Non-NULL capability tag (`cap_tag != 8'h00`) -> ERR_INVALID_CAP (0x01)
//   3. Required permission bits (`(cap_rights & req_rights) == req_rights`) -> ERR_RIGHTS_DENIED (0x02)
//   4. Full 16-bit PID ownership (`caller_pid != 0 && caller_pid == owner_pid`) -> ERR_PROC_MISMATCH (0x0C)
//   5. Valid bounds (`[req_base, req_base + req_len) subset of [cap_base, cap_bound)`) -> ERR_OUT_OF_BOUNDS (0x03)

`include "fluid_cap_defs.vh"

module fluid_cap_check #(
    parameter ENFORCE_CAP    = 1,
    parameter CHECK_BOUNDS   = 1,
    parameter ADDR_W         = 32,
    parameter FAST_CSA       = 0,
    parameter BASE_MONOTONIC = 0
)(
    input  wire [`TOKEN_WIDTH-1:0] tok,
    input  wire                    cap_sealed,
    input  wire [7:0]              req_rights,
    input  wire                    check_bounds,
    input  wire [31:0]             req_base,
    input  wire [31:0]             req_len,

    output wire                    cap_ok,
    output wire [63:0]             err_code
);

    wire [7:0]  cap_tag    = `GET_CAP_TAG(tok);
    wire [7:0]  cap_rights = `GET_CAP_RIGHTS(tok);
    wire [31:0] cap_base   = `GET_CAP_BASE(tok);
    wire [31:0] cap_bound  = `GET_CAP_BOUND(tok);
    wire [15:0] owner_pid  = `GET_OWNER_PID(tok);
    wire [15:0] caller_pid = `GET_CALLER_PID(tok);

    wire        bad_seal   = (!cap_sealed) || (cap_tag == 8'h00);
    wire        bad_rights = ((cap_rights & req_rights) != req_rights);

    // Explicit 2-bit pair LUT4 tree (11 LUT4, 0 ALU -> prevents Gowin synthesizing 16-ALU carry chain!)
    (* syn_keep = 1 *) wire [7:0] pid_pair_neq;
    (* syn_keep = 1 *) wire [3:0] pid_nib_nz;
    genvar gp;
    generate
        for (gp = 0; gp < 8; gp = gp + 1) begin : g_pid_cmp
            assign pid_pair_neq[gp] = (caller_pid[2*gp +: 2] != owner_pid[2*gp +: 2]);
        end
        for (gp = 0; gp < 4; gp = gp + 1) begin : g_pid_nz
            assign pid_nib_nz[gp] = |caller_pid[4*gp +: 4];
        end
    endgenerate
    wire        pid_neq    = (|pid_pair_neq[3:0]) | (|pid_pair_neq[7:4]);
    wire        pid_zero   = !(|pid_nib_nz);
    wire        bad_pid    = pid_zero || pid_neq;

    wire bad_bounds;
    generate
        if (CHECK_BOUNDS != 0 && ADDR_W < 32 && FAST_CSA != 0) begin : g_chk_b_csa
            // Exact 32-bit security with single-carry 3:2 CSA bounds check:
            //   req_base + req_len > cap_bound  <==>  req_base + req_len + ~cap_bound >= 2^ADDR_W
            wire hi_nz = (|req_base[31:ADDR_W]) || (|req_len[31:ADDR_W]) ||
                         (|cap_base[31:ADDR_W]) || (|cap_bound[31:ADDR_W]);
            wire [ADDR_W-1:0] rb_n    = req_base[ADDR_W-1:0];
            wire [ADDR_W-1:0] rl_n    = req_len[ADDR_W-1:0];
            wire [ADDR_W-1:0] nb_n    = ~cap_bound[ADDR_W-1:0];
            wire [ADDR_W-1:0] csa_s   = rb_n ^ rl_n ^ nb_n;
            wire [ADDR_W-1:0] csa_c   = (rb_n & rl_n) | (rb_n & nb_n) | (rl_n & nb_n);
            wire [ADDR_W:0]   csa_sum = {1'b0, csa_s} + {1'b0, csa_c[ADDR_W-2:0], 1'b0};
            wire              oob_end = csa_c[ADDR_W-1] || csa_sum[ADDR_W];
            assign bad_bounds = check_bounds &&
                                (hi_nz || (rl_n == {ADDR_W{1'b0}}) ||
                                 ((BASE_MONOTONIC == 0) && (rb_n < cap_base[ADDR_W-1:0])) || oob_end);
        end else if (CHECK_BOUNDS != 0 && ADDR_W < 32) begin : g_chk_b_diff
            // Exact 32-bit bounds check via single subtractor `diff = cap_bound - req_base; diff < req_len`:
            // For constant req_len (8/34/72), `diff < CONST` folds to 7-8 LUT4s / 0 ALUs (-40 Logic/PE vs CSA)!
            wire hi_nz = (|req_base[31:ADDR_W]) || (|req_len[31:ADDR_W]) ||
                         (|cap_base[31:ADDR_W]) || (|cap_bound[31:ADDR_W]);
            wire [ADDR_W-1:0] rb_n = req_base[ADDR_W-1:0];
            wire [ADDR_W-1:0] rl_n = req_len[ADDR_W-1:0];
            wire [ADDR_W:0]   diff = {1'b0, cap_bound[ADDR_W-1:0]} - {1'b0, rb_n};
            wire              oob_end = diff[ADDR_W] || (diff[ADDR_W-1:0] < rl_n);
            assign bad_bounds = check_bounds &&
                                (hi_nz || (rl_n == {ADDR_W{1'b0}}) ||
                                 ((BASE_MONOTONIC == 0) && (rb_n < cap_base[ADDR_W-1:0])) || oob_end);
        end else if (CHECK_BOUNDS != 0) begin : g_chk_b
            wire [32:0] diff = {1'b0, cap_bound} - {1'b0, req_base};
            assign bad_bounds = check_bounds &&
                                ((req_len == 32'd0) || (req_base < cap_base) ||
                                 diff[32] || (diff[31:0] < req_len));
        end else begin : g_no_b
            assign bad_bounds = 1'b0;
        end
    endgenerate

    wire fail = (ENFORCE_CAP != 0) && (bad_seal || bad_rights || bad_pid || bad_bounds);

    assign cap_ok   = !fail;
    assign err_code = bad_seal   ? `ERR_INVALID_CAP   :
                      bad_pid    ? `ERR_PROC_MISMATCH :
                      bad_rights ? `ERR_RIGHTS_DENIED :
                      bad_bounds ? `ERR_OUT_OF_BOUNDS :
                                   64'h0;

endmodule
