// Canonical 256-Bit Reactive Conditional Branch PE (pe_reactive_branch)
//
// Hardware-enforced conditional execution with UNTAKEN-PATH RETRACTION:
//   - Port 0 = condition (nonzero -> TRUE_DEST, zero -> FALSE_DEST)
//   - Port 1 = data payload
//   - Pull ports: 128 = true branch PULL, 129 = false branch PULL
//   - Flipping condition while previous branch is active emits `REACTIVE_DROP` to the
//     now-untaken branch (triggering 1-cycle rollback on downstream ReactiveMemory!)
//     before emitting the new epoch token to the newly taken branch!
//   - Mandatory `fluid_cap_check` on EVERY ingress token; zeroed [127:0] on TTYPE_ERROR.

`include "reactive_defs.vh"
`include "pe_interface.vh"

module pe_reactive_branch #(
    parameter [15:0] PE_ID          = `PE_ID_RBRANCH0,
    parameter [15:0] TRUE_DEST      = `PE_ID_RMEM0,
    parameter [7:0]  TRUE_PORT      = 8'd1,
    parameter [15:0] FALSE_DEST     = `PE_SINK,
    parameter [7:0]  FALSE_PORT     = 8'd2,
    parameter        HOLD_UNTIL_PULL = 1,
    parameter        REQUIRE_EPOCH_MATCH = 1,
    parameter        ENFORCE_CAP    = 1
)(
    input  wire        clk,
    input  wire        rst_n,

    `PE_INPUT_PORTS,
    input  wire        in_cap_sealed,

    `PE_OUTPUT_PORTS,
    output reg         out_cap_sealed,

    output wire        dbg_busy,
    output reg  [15:0] dbg_retracts,
    output reg  [15:0] dbg_stale_rej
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

    reg         c_valid, c_inv, c_val;
    reg  [15:0] c_epoch;
    reg         d_valid, d_inv;
    reg  [63:0] d_val;
    reg  [15:0] d_epoch;

    reg  [127:0] saved_cap_tail;
    reg          saved_cap_sealed;
    reg  [7:0]   saved_domain;

    reg  [15:0] active_epoch;
    reg         dirty;
    reg         out_held;
    reg         out_branch; // 1 = true branch active, 0 = false branch active
    reg  [15:0] out_epoch;

    reg                      tx_valid;
    reg  [`TOKEN_WIDTH-1:0]  tx_tok;
    reg                      pend_err, pend_retract, pend_data;
    reg                      retract_branch; // 1 = retract true, 0 = retract false
    reg                      send_branch;
    reg  [63:0]              send_val;
    reg  [15:0]              send_epoch;
    reg  [7:0]               send_domain;
    reg  [63:0]              pend_err_code;

    assign out_valid = tx_valid;
    assign out_token = tx_tok;
    assign dbg_busy  = tx_valid || pend_err || pend_retract || pend_data || (dirty && c_valid && !c_inv && d_valid && !d_inv);
    assign in_ready  = !(pend_err || pend_retract || pend_data);

    wire [15:0] eff_epoch = in_has_ep ? in_epoch : (active_epoch + 16'd1);
    wire stale_c = in_has_ep && c_valid && (in_epoch < c_epoch);
    wire stale_d = in_has_ep && d_valid && (in_epoch < d_epoch);
    wire [15:0] max_ep = (c_epoch >= d_epoch) ? c_epoch : d_epoch;
    wire [15:0] fire_ep = (active_epoch >= max_ep) ? active_epoch : max_ep;
    wire epoch_ok = (REQUIRE_EPOCH_MATCH == 0) || (c_epoch == d_epoch);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            c_valid          <= 1'b0; c_inv <= 1'b0; c_val <= 1'b0; c_epoch <= 16'd0;
            d_valid          <= 1'b0; d_inv <= 1'b0; d_val <= 64'd0; d_epoch <= 16'd0;
            saved_cap_tail   <= 128'd0;
            saved_cap_sealed <= 1'b0;
            saved_domain     <= 8'd0;
            active_epoch     <= 16'd0;
            dirty            <= 1'b0;
            out_held         <= 1'b0;
            out_branch       <= 1'b0;
            out_epoch        <= 16'd0;
            tx_valid         <= 1'b0;
            tx_tok           <= {`TOKEN_WIDTH{1'b0}};
            out_cap_sealed   <= 1'b0;
            pend_err         <= 1'b0;
            pend_retract     <= 1'b0;
            pend_data        <= 1'b0;
            retract_branch   <= 1'b0;
            send_branch      <= 1'b0;
            send_val         <= 64'd0;
            send_epoch       <= 16'd0;
            send_domain      <= 8'd0;
            pend_err_code    <= 64'd0;
            dbg_retracts     <= 16'd0;
            dbg_stale_rej    <= 16'd0;
        end else begin
            if (tx_valid && out_ready) begin
                tx_valid <= 1'b0;
            end

            // 1. Ingress handling
            if (in_valid && in_ready) begin
                if (!cap_ok) begin
                    pend_err      <= 1'b1;
                    pend_err_code <= cap_err_code;
                    send_domain   <= in_req_id;
                end else if (in_is_pul) begin
                    // Taken-only PULL: port 128 = true branch, port 129 = false branch
                    if (in_has_ep && out_held && (in_epoch < out_epoch)) begin
                        dbg_stale_rej <= dbg_stale_rej + 16'd1;
                    end else if (out_held && ((out_branch && in_port == 8'd128) || (!out_branch && in_port == 8'd129))) begin
                        out_held <= 1'b0;
                        c_valid  <= 1'b0; c_inv <= 1'b0;
                        d_valid  <= 1'b0; d_inv <= 1'b0;
                    end
                end else if (in_is_drp) begin
                    if (in_port == 8'd0) begin c_valid <= 1'b0; c_inv <= 1'b0; end
                    if (in_port == 8'd1) begin d_valid <= 1'b0; d_inv <= 1'b0; end
                    dirty <= 1'b0;
                    if (out_held) begin
                        out_held       <= 1'b0;
                        pend_retract   <= 1'b1;
                        retract_branch <= out_branch;
                        send_epoch     <= eff_epoch + 16'd1;
                        send_domain    <= in_req_id;
                        dbg_retracts   <= dbg_retracts + 16'd1;
                    end
                end else if (in_is_inv) begin
                    if (in_port == 8'd0) c_inv <= 1'b1;
                    if (in_port == 8'd1) d_inv <= 1'b1;
                end else if (in_is_dat) begin
                    if ((in_port == 8'd0 && stale_c) || (in_port == 8'd1 && stale_d)) begin
                        dbg_stale_rej <= dbg_stale_rej + 16'd1;
                    end else begin
                        if (eff_epoch > active_epoch) active_epoch <= eff_epoch;
                        saved_cap_tail   <= in_token[127:0];
                        saved_cap_sealed <= in_cap_sealed;
                        saved_domain     <= in_req_id;
                        if (in_port == 8'd0) begin
                            c_valid <= 1'b1;
                            c_inv   <= 1'b0;
                            c_val   <= (in_value != 64'd0);
                            c_epoch <= eff_epoch;
                            dirty   <= 1'b1;
                        end else if (in_port == 8'd1) begin
                            d_valid <= 1'b1;
                            d_inv   <= 1'b0;
                            d_val   <= in_value;
                            d_epoch <= eff_epoch;
                            dirty   <= 1'b1;
                        end
                    end
                end
            end else if (dirty && c_valid && !c_inv && d_valid && !d_inv && epoch_ok && !pend_retract && !pend_data && !pend_err) begin
                // 2. Fire branch: if switching from an active previous branch, RETRACT it with REACTIVE_DROP!
                dirty        <= 1'b0;
                active_epoch <= fire_ep;
                send_branch  <= c_val;
                send_val     <= d_val;
                send_epoch   <= fire_ep;
                send_domain  <= saved_domain;
                pend_data    <= 1'b1;

                if (out_held && (out_branch != c_val)) begin
                    pend_retract   <= 1'b1;
                    retract_branch <= out_branch;
                    dbg_retracts   <= dbg_retracts + 16'd1;
                end

                if (HOLD_UNTIL_PULL != 0) begin
                    out_held   <= 1'b1;
                    out_branch <= c_val;
                    out_epoch  <= fire_ep;
                end else begin
                    out_held <= 1'b0;
                    c_valid  <= 1'b0;
                    d_valid  <= 1'b0;
                end
            end

            // 3. Emit pending error -> untaken-path REACTIVE_DROP -> taken-path DATA
            if (!tx_valid || out_ready) begin
                if (pend_err) begin
                    pend_err       <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= 1'b0;
                    tx_tok         <= {`PE_SINK, 8'd0, `TTYPE_ERROR, send_domain, 8'h00, 16'd0, pend_err_code, 128'd0};
                end else if (pend_retract) begin
                    pend_retract   <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= saved_cap_sealed;
                    tx_tok         <= {retract_branch ? TRUE_DEST : FALSE_DEST,
                                       retract_branch ? TRUE_PORT : FALSE_PORT,
                                       `TTYPE_NULL, send_domain, `FLAGS_REACTIVE_DROP, send_epoch, 64'd0, saved_cap_tail};
                end else if (pend_data) begin
                    pend_data      <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= saved_cap_sealed;
                    tx_tok         <= {send_branch ? TRUE_DEST : FALSE_DEST,
                                       send_branch ? TRUE_PORT : FALSE_PORT,
                                       `TTYPE_UINT64, send_domain, `FLAGS_REACTIVE_DATA, send_epoch, send_val, saved_cap_tail};
                end
            end
        end
    end

endmodule
