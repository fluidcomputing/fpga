// Canonical 256-Bit WaitAll Barrier PE (pe_wait_all)
//
// Hierarchical reactive subgraph entry boundary (2 functional inputs -> 2 internal outputs):
//   - Atomic activation: both port 0 and port 1 must be valid before either enters the subgraph;
//     both outputs emit with unified `barrier_epoch = max(ep0, ep1)`.
//   - Coupled invalidation/drop: overwriting/invalidating/dropping either input invalidates/drops BOTH.
//   - All-consumed backward release: external inputs stay latched until BOTH internal consumers
//     confirm via REACTIVE_PULL on ports 128 & 129!
//   - Mandatory `fluid_cap_check` on EVERY ingress token.

`include "reactive_defs.vh"
`include "pe_interface.vh"

module pe_wait_all #(
    parameter [15:0] PE_ID       = `PE_ID_RWAIT0,
    parameter [15:0] OUT0_DEST   = `PE_ID_RALU0,
    parameter [7:0]  OUT0_PORT   = 8'd0,
    parameter [15:0] OUT1_DEST   = `PE_ID_RALU0,
    parameter [7:0]  OUT1_PORT   = 8'd1,
    parameter        ENFORCE_CAP = 1
)(
    input  wire        clk,
    input  wire        rst_n,

    `PE_INPUT_PORTS,
    input  wire        in_cap_sealed,

    `PE_OUTPUT_PORTS,
    output reg         out_cap_sealed,

    output wire        dbg_busy
);

    wire        cap_ok;
    wire [63:0] cap_err_code;
    fluid_cap_check #(
        .ENFORCE_CAP  (ENFORCE_CAP),
        .CHECK_BOUNDS (0)
    ) u_cap (
        .tok          (in_token),
        .cap_sealed   (in_cap_sealed),
        .req_rights   (`CAP_RIGHT_EXEC),
        .check_bounds (1'b0),
        .req_base     (32'd0),
        .req_len      (32'd0),
        .cap_ok       (cap_ok),
        .err_code     (cap_err_code)
    );

    wire [7:0]  in_port   = `GET_PORT(in_token);
    wire [7:0]  in_req_id = `GET_REQ_ID(in_token);
    wire [15:0] in_epoch  = `GET_SEQ_ID(in_token);
    wire [63:0] in_value  = `GET_VALUE(in_token);
    wire        in_has_ep = `HAS_EPOCH(in_token);
    wire        in_is_inv = `IS_R_INV(in_token);
    wire        in_is_pul = `IS_R_PULL(in_token);
    wire        in_is_drp = `IS_R_DROP(in_token);
    wire        in_is_dat = !`IS_R_CTRL(in_token);

    reg         p0_valid, p0_inv;
    reg  [63:0] p0_val;
    reg  [15:0] p0_epoch;
    reg         p1_valid, p1_inv;
    reg  [63:0] p1_val;
    reg  [15:0] p1_epoch;

    reg  [127:0] saved_cap_tail;
    reg          saved_cap_sealed;
    reg  [7:0]   saved_domain;

    reg  [15:0] active_epoch;
    reg  [1:0]  out_active;
    reg  [1:0]  out_inv;
    reg         dirty;

    reg                      tx_valid;
    reg  [`TOKEN_WIDTH-1:0]  tx_tok;
    reg                      pend_err, pend_inv0, pend_inv1, pend_drp0, pend_drp1, pend_d0, pend_d1;
    reg  [15:0]              send_epoch;
    reg  [7:0]               send_domain;
    reg  [63:0]              pend_err_code;

    wire any_pend = pend_err || pend_inv0 || pend_inv1 || pend_drp0 || pend_drp1 || pend_d0 || pend_d1;
    assign out_valid = tx_valid;
    assign out_token = tx_tok;
    assign dbg_busy  = tx_valid || any_pend || (dirty && p0_valid && !p0_inv && p1_valid && !p1_inv);
    assign in_ready  = !any_pend;

    wire [15:0] eff_epoch = in_has_ep ? in_epoch : (active_epoch + 16'd1);
    wire [15:0] max_ep    = (p0_epoch >= p1_epoch) ? p0_epoch : p1_epoch;
    wire [15:0] fire_ep   = (active_epoch >= max_ep) ? active_epoch : max_ep;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p0_valid <= 1'b0; p0_inv <= 1'b0; p0_val <= 64'd0; p0_epoch <= 16'd0;
            p1_valid <= 1'b0; p1_inv <= 1'b0; p1_val <= 64'd0; p1_epoch <= 16'd0;
            saved_cap_tail <= 128'd0; saved_cap_sealed <= 1'b0; saved_domain <= 8'd0;
            active_epoch <= 16'd0; out_active <= 2'b00; out_inv <= 2'b00; dirty <= 1'b0;
            tx_valid <= 1'b0; tx_tok <= {`TOKEN_WIDTH{1'b0}}; out_cap_sealed <= 1'b0;
            pend_err <= 1'b0; pend_inv0 <= 1'b0; pend_inv1 <= 1'b0;
            pend_drp0 <= 1'b0; pend_drp1 <= 1'b0; pend_d0 <= 1'b0; pend_d1 <= 1'b0;
            send_epoch <= 16'd0; send_domain <= 8'd0; pend_err_code <= 64'd0;
        end else begin
            if (tx_valid && out_ready) tx_valid <= 1'b0;

            if (in_valid && in_ready) begin
                if (!cap_ok) begin
                    pend_err      <= 1'b1;
                    pend_err_code <= cap_err_code;
                    send_domain   <= in_req_id;
                end else if (in_is_pul) begin
                    // All-2-consumed backward release on ports 128 and 129
                    if (in_port == 8'd128) begin out_active[0] <= 1'b0; out_inv[0] <= 1'b0; end
                    if (in_port == 8'd129) begin out_active[1] <= 1'b0; out_inv[1] <= 1'b0; end
                    if ((in_port == 8'd128 && !out_active[1]) || (in_port == 8'd129 && !out_active[0])) begin
                        p0_valid <= 1'b0; p0_inv <= 1'b0;
                        p1_valid <= 1'b0; p1_inv <= 1'b0;
                    end
                end else if (in_is_drp) begin
                    if (in_port == 8'd0) begin p0_valid <= 1'b0; p0_inv <= 1'b0; end
                    if (in_port == 8'd1) begin p1_valid <= 1'b0; p1_inv <= 1'b0; end
                    dirty <= 1'b0;
                    if (out_active != 2'b00) begin
                        pend_drp0   <= out_active[0];
                        pend_drp1   <= out_active[1];
                        out_active  <= 2'b00;
                        out_inv     <= 2'b00;
                        send_epoch  <= eff_epoch + 16'd1;
                        send_domain <= in_req_id;
                    end
                end else if (in_is_inv) begin
                    if (in_port == 8'd0) p0_inv <= 1'b1;
                    if (in_port == 8'd1) p1_inv <= 1'b1;
                    if ((out_active & ~out_inv) != 2'b00) begin
                        pend_inv0   <= out_active[0] && !out_inv[0];
                        pend_inv1   <= out_active[1] && !out_inv[1];
                        out_inv     <= out_active;
                        send_epoch  <= eff_epoch;
                        send_domain <= in_req_id;
                    end
                end else if (in_is_dat) begin
                    if (eff_epoch > active_epoch) active_epoch <= eff_epoch;
                    saved_cap_tail   <= in_token[127:0];
                    saved_cap_sealed <= in_cap_sealed;
                    saved_domain     <= in_req_id;
                    if ((out_active & ~out_inv) != 2'b00) begin
                        pend_inv0   <= out_active[0] && !out_inv[0];
                        pend_inv1   <= out_active[1] && !out_inv[1];
                        out_inv     <= out_active;
                        send_epoch  <= (eff_epoch > active_epoch) ? eff_epoch : active_epoch;
                        send_domain <= in_req_id;
                    end
                    if (in_port == 8'd0) begin
                        p0_valid <= 1'b1; p0_inv <= 1'b0; p0_val <= in_value; p0_epoch <= eff_epoch; dirty <= 1'b1;
                    end else if (in_port == 8'd1) begin
                        p1_valid <= 1'b1; p1_inv <= 1'b0; p1_val <= in_value; p1_epoch <= eff_epoch; dirty <= 1'b1;
                    end
                end
            end else if (dirty && p0_valid && !p0_inv && p1_valid && !p1_inv &&
                         ((out_active & ~out_inv) == 2'b00) && !any_pend) begin
                dirty        <= 1'b0;
                active_epoch <= fire_ep;
                send_epoch   <= fire_ep;
                send_domain  <= saved_domain;
                pend_d0      <= 1'b1;
                pend_d1      <= 1'b1;
                out_active   <= 2'b11;
                out_inv      <= 2'b00;
            end

            if (!tx_valid || out_ready) begin
                if (pend_err) begin
                    pend_err <= 1'b0; tx_valid <= 1'b1; out_cap_sealed <= 1'b0;
                    tx_tok   <= {`PE_SINK, 8'd0, `TTYPE_ERROR, send_domain, 8'h00, 16'd0, pend_err_code, 128'd0};
                end else if (pend_inv0) begin
                    pend_inv0 <= 1'b0; tx_valid <= 1'b1; out_cap_sealed <= saved_cap_sealed;
                    tx_tok    <= {OUT0_DEST, OUT0_PORT, `TTYPE_NULL, send_domain, `FLAGS_REACTIVE_INV, send_epoch, 64'd0, saved_cap_tail};
                end else if (pend_inv1) begin
                    pend_inv1 <= 1'b0; tx_valid <= 1'b1; out_cap_sealed <= saved_cap_sealed;
                    tx_tok    <= {OUT1_DEST, OUT1_PORT, `TTYPE_NULL, send_domain, `FLAGS_REACTIVE_INV, send_epoch, 64'd0, saved_cap_tail};
                end else if (pend_drp0) begin
                    pend_drp0 <= 1'b0; tx_valid <= 1'b1; out_cap_sealed <= saved_cap_sealed;
                    tx_tok    <= {OUT0_DEST, OUT0_PORT, `TTYPE_NULL, send_domain, `FLAGS_REACTIVE_DROP, send_epoch, 64'd0, saved_cap_tail};
                end else if (pend_drp1) begin
                    pend_drp1 <= 1'b0; tx_valid <= 1'b1; out_cap_sealed <= saved_cap_sealed;
                    tx_tok    <= {OUT1_DEST, OUT1_PORT, `TTYPE_NULL, send_domain, `FLAGS_REACTIVE_DROP, send_epoch, 64'd0, saved_cap_tail};
                end else if (pend_d0) begin
                    pend_d0 <= 1'b0; tx_valid <= 1'b1; out_cap_sealed <= saved_cap_sealed;
                    tx_tok  <= {OUT0_DEST, OUT0_PORT, `TTYPE_UINT64, send_domain, `FLAGS_REACTIVE_DATA, send_epoch, p0_val, saved_cap_tail};
                end else if (pend_d1) begin
                    pend_d1 <= 1'b0; tx_valid <= 1'b1; out_cap_sealed <= saved_cap_sealed;
                    tx_tok  <= {OUT1_DEST, OUT1_PORT, `TTYPE_UINT64, send_domain, `FLAGS_REACTIVE_DATA, send_epoch, p1_val, saved_cap_tail};
                end
            end
        end
    end

endmodule
