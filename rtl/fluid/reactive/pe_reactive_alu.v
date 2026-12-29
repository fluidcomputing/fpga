// Canonical 256-Bit Reactive ALU Processing Element (pe_reactive_alu)
//
// Hardware-enforced reactive dataflow invariants (0 DSPs, pure LUT4/FF):
//   - Mandatory `fluid_cap_check` on EVERY ingress token; sanitized zero-[127:0] TTYPE_ERROR on fault
//   - Monotonic 16-bit `epoch_id` (`sequence_id`): rejects strictly older stale tokens
//   - Configurable multi-cycle latency (`LATENCY_CYCLES`): mid-flight overwrite/INVALIDATE/DROP
//     cancels in-flight computation and suppresses both stale values AND stale errors (DIV_ZERO)
//   - Unconsumed-output invalidation: emits REACTIVE_INVALIDATE downstream and immediately recomputes
//   - Per-port `PORT0_CONST` / `PORT1_CONST` modes + backward REACTIVE_PULL on port 3
//   - Optional `REQUIRE_EPOCH_MATCH` for glitch-free diamond reconvergence behind WaitAll

`include "reactive_defs.vh"
`include "pe_interface.vh"

module pe_reactive_alu #(
    parameter [15:0] PE_ID               = `PE_ID_RALU0,
    parameter [15:0] OUT_DEST            = `PE_SINK,
    parameter [7:0]  OUT_PORT            = 8'd0,
    parameter [3:0]  DEFAULT_OP          = `RALU_OP_ADD,
    parameter        LATENCY_CYCLES      = 4,
    parameter        HOLD_UNTIL_PULL     = 1,
    parameter        PORT0_CONST         = 0,
    parameter        PORT1_CONST         = 0,
    parameter        REQUIRE_EPOCH_MATCH = 0,
    parameter        HAS_UP0_ACK         = 0,
    parameter [15:0] UP0_DEST            = `PE_SINK,
    parameter [7:0]  UP0_PORT            = 8'd128,
    parameter        HAS_UP1_ACK         = 0,
    parameter [15:0] UP1_DEST            = `PE_SINK,
    parameter [7:0]  UP1_PORT            = 8'd129,
    parameter        ENFORCE_CAP         = 1
)(
    input  wire        clk,
    input  wire        rst_n,

    `PE_INPUT_PORTS,
    input  wire        in_cap_sealed,

    `PE_OUTPUT_PORTS,
    output reg         out_cap_sealed,

    output wire        dbg_busy,
    output reg  [15:0] dbg_stale_rej,
    output reg  [15:0] dbg_inv_cnt,
    output reg  [15:0] dbg_cancel_cnt
);

    // Mandatory hardware capability check on every ingress token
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

    // Decode incoming canonical 256-bit token
    wire [7:0]  in_port   = `GET_PORT(in_token);
    wire [7:0]  in_req_id = `GET_REQ_ID(in_token);
    wire [15:0] in_epoch  = `GET_SEQ_ID(in_token);
    wire [63:0] in_value  = `GET_VALUE(in_token);
    wire        in_has_ep = `HAS_EPOCH(in_token);
    wire        in_is_inv = `IS_R_INV(in_token);
    wire        in_is_pul = `IS_R_PULL(in_token);
    wire        in_is_drp = `IS_R_DROP(in_token);
    wire        in_is_dat = !`IS_R_CTRL(in_token);

    // Input port registers (ports 0 & 1; optional op override on port 2)
    reg         p0_valid, p0_inv;
    reg  [63:0] p0_val;
    reg  [15:0] p0_epoch;

    reg         p1_valid, p1_inv;
    reg  [63:0] p1_val;
    reg  [15:0] p1_epoch;

    reg  [3:0]  cur_op;
    reg  [127:0] saved_cap_tail;
    reg          saved_cap_sealed;
    reg  [7:0]   saved_domain;

    // Reactive output & epoch-versioned pipeline state
    reg  [15:0] active_epoch;
    reg         dirty;
    reg         out_held;
    reg         out_inv;
    reg  [15:0] out_epoch;

    // Multi-cycle in-flight pipeline registers
    reg         pipe_valid;
    reg  [3:0]  pipe_rem;
    reg  [15:0] pipe_epoch;
    reg  [7:0]  pipe_domain;
    reg         pipe_is_err;
    reg  [63:0] pipe_result;

    // Output TX register + 2-slot control queue (for INVALIDATE / DROP / UP0_PULL / UP1_PULL / ERR)
    reg                      tx_valid;
    reg  [`TOKEN_WIDTH-1:0]  tx_tok;
    reg                      pend_inv, pend_drp, pend_up0, pend_up1, pend_err;
    reg  [15:0]              pend_epoch;
    reg  [7:0]               pend_domain;
    reg  [63:0]              pend_err_code;

    assign out_valid = tx_valid;
    assign out_token = tx_tok;
    assign dbg_busy  = tx_valid || pipe_valid || pend_inv || pend_drp || pend_up0 || pend_up1 || pend_err;

    // Accept ingress whenever no pending error/ctrl collision (prevents dropping ctrl pulses)
    wire ctrl_busy = pend_inv || pend_drp || pend_up0 || pend_up1 || pend_err;
    assign in_ready = !ctrl_busy;

    // Stale-epoch helpers
    wire [15:0] eff_epoch = in_has_ep ? in_epoch : (active_epoch + 16'd1);
    wire stale_p0   = in_has_ep && p0_valid && (in_epoch < p0_epoch);
    wire stale_p1   = in_has_ep && p1_valid && (in_epoch < p1_epoch);
    wire stale_pull = in_has_ep && out_held && (in_epoch < out_epoch);

    // Firing condition (with optional glitch-free epoch alignment)
    wire inputs_ready = p0_valid && !p0_inv && p1_valid && !p1_inv;
    wire epoch_aligned = (REQUIRE_EPOCH_MATCH == 0) ||
                         (PORT0_CONST != 0) || (PORT1_CONST != 0) ||
                         (p0_epoch == p1_epoch);
    wire can_launch = !pipe_valid && dirty && (!out_held || out_inv) && inputs_ready && epoch_aligned;

    // Combinational ALU result (zero Gowin DSPs!)
    reg [63:0] alu_res;
    reg        alu_err;
    always @(*) begin
        alu_err = 1'b0;
        case (cur_op)
            `RALU_OP_ADD:    alu_res = p0_val + p1_val;
            `RALU_OP_SUB:    alu_res = p0_val - p1_val;
            `RALU_OP_AND:    alu_res = p0_val & p1_val;
            `RALU_OP_OR:     alu_res = p0_val | p1_val;
            `RALU_OP_XOR:    alu_res = p0_val ^ p1_val;
            `RALU_OP_DIVCHK: begin
                if (p1_val == 64'd0) begin
                    alu_err = 1'b1;
                    alu_res = `ERR_DIV_ZERO;
                end else begin
                    // Simple shift/sub proof op (exact p0 >> p1[5:0] or p0 - p1, 0 DSPs)
                    alu_res = p0_val - p1_val;
                end
            end
            default: alu_res = p0_val + p1_val;
        endcase
    end

    wire [15:0] max_ep_01 = (p0_epoch >= p1_epoch) ? p0_epoch : p1_epoch;
    wire [15:0] launch_ep = (active_epoch >= max_ep_01) ? active_epoch : max_ep_01;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p0_valid         <= 1'b0;
            p0_inv           <= 1'b0;
            p0_val           <= 64'd0;
            p0_epoch         <= 16'd0;
            p1_valid         <= 1'b0;
            p1_inv           <= 1'b0;
            p1_val           <= 64'd0;
            p1_epoch         <= 16'd0;
            cur_op           <= DEFAULT_OP;
            saved_cap_tail   <= 128'd0;
            saved_cap_sealed <= 1'b0;
            saved_domain     <= 8'd0;
            active_epoch     <= 16'd0;
            dirty            <= 1'b0;
            out_held         <= 1'b0;
            out_inv          <= 1'b0;
            out_epoch        <= 16'd0;
            pipe_valid       <= 1'b0;
            pipe_rem         <= 4'd0;
            pipe_epoch       <= 16'd0;
            pipe_domain      <= 8'd0;
            pipe_is_err      <= 1'b0;
            pipe_result      <= 64'd0;
            tx_valid         <= 1'b0;
            tx_tok           <= {`TOKEN_WIDTH{1'b0}};
            out_cap_sealed   <= 1'b0;
            pend_inv         <= 1'b0;
            pend_drp         <= 1'b0;
            pend_up0         <= 1'b0;
            pend_up1         <= 1'b0;
            pend_err         <= 1'b0;
            pend_epoch       <= 16'd0;
            pend_domain      <= 8'd0;
            pend_err_code    <= 64'd0;
            dbg_stale_rej    <= 16'd0;
            dbg_inv_cnt      <= 16'd0;
            dbg_cancel_cnt   <= 16'd0;
        end else begin
            // Clear TX when accepted by router
            if (tx_valid && out_ready) begin
                tx_valid <= 1'b0;
            end

            // 1. Handle incoming token
            if (in_valid && in_ready) begin
                if (!cap_ok) begin
                    // Sanitized error token: zero lower [127:0] capability/nonce bits!
                    pend_err      <= 1'b1;
                    pend_err_code <= cap_err_code;
                    pend_domain   <= in_req_id;
                end else if (in_is_pul) begin
                    if (stale_pull) begin
                        dbg_stale_rej <= dbg_stale_rej + 16'd1;
                    end else begin
                        out_held <= 1'b0;
                        out_inv  <= 1'b0;
                        if (PORT0_CONST == 0 && p0_valid) begin
                            p0_valid <= 1'b0;
                            p0_inv   <= 1'b0;
                            if (HAS_UP0_ACK != 0) pend_up0 <= 1'b1;
                        end
                        if (PORT1_CONST == 0 && p1_valid) begin
                            p1_valid <= 1'b0;
                            p1_inv   <= 1'b0;
                            if (HAS_UP1_ACK != 0) pend_up1 <= 1'b1;
                        end
                        pend_epoch  <= in_has_ep ? in_epoch : out_epoch;
                        pend_domain <= (in_req_id != 8'd0) ? in_req_id : saved_domain;
                    end
                end else if (in_is_drp) begin
                    if ((in_port == 8'd0 && stale_p0) || (in_port == 8'd1 && stale_p1)) begin
                        dbg_stale_rej <= dbg_stale_rej + 16'd1;
                    end else begin
                        if (in_port == 8'd0) begin p0_valid <= 1'b0; p0_inv <= 1'b0; end
                        if (in_port == 8'd1) begin p1_valid <= 1'b0; p1_inv <= 1'b0; end
                        dirty <= 1'b0;
                        if (eff_epoch >= active_epoch) active_epoch <= eff_epoch + 16'd1;
                        else active_epoch <= active_epoch + 16'd1;
                        if (pipe_valid) begin
                            pipe_valid     <= 1'b0;
                            dbg_cancel_cnt <= dbg_cancel_cnt + 16'd1;
                        end
                        if (out_held) begin
                            out_held    <= 1'b0;
                            out_inv     <= 1'b0;
                            pend_drp    <= 1'b1;
                            pend_epoch  <= eff_epoch + 16'd1;
                            pend_domain <= in_req_id;
                        end
                    end
                end else if (in_is_inv) begin
                    if ((in_port == 8'd0 && stale_p0) || (in_port == 8'd1 && stale_p1)) begin
                        dbg_stale_rej <= dbg_stale_rej + 16'd1;
                    end else begin
                        if (in_port == 8'd0) begin p0_inv <= 1'b1; if (eff_epoch > p0_epoch) p0_epoch <= eff_epoch; end
                        if (in_port == 8'd1) begin p1_inv <= 1'b1; if (eff_epoch > p1_epoch) p1_epoch <= eff_epoch; end
                        if (eff_epoch > active_epoch) active_epoch <= eff_epoch;
                        if (pipe_valid) begin
                            pipe_valid     <= 1'b0;
                            dbg_cancel_cnt <= dbg_cancel_cnt + 16'd1;
                        end
                        if (out_held && !out_inv) begin
                            out_inv     <= 1'b1;
                            pend_inv    <= 1'b1;
                            pend_epoch  <= (eff_epoch > active_epoch) ? eff_epoch : active_epoch;
                            pend_domain <= in_req_id;
                            dbg_inv_cnt <= dbg_inv_cnt + 16'd1;
                        end
                    end
                end else if (in_is_dat) begin
                    if ((in_port == 8'd0 && stale_p0) || (in_port == 8'd1 && stale_p1)) begin
                        dbg_stale_rej <= dbg_stale_rej + 16'd1;
                    end else begin
                        // Overwrite / in-flight cancellation / unconsumed output invalidation
                        if (pipe_valid) begin
                            pipe_valid     <= 1'b0;
                            dbg_cancel_cnt <= dbg_cancel_cnt + 16'd1;
                        end
                        if (out_held && !out_inv) begin
                            out_inv     <= 1'b1;
                            pend_inv    <= 1'b1;
                            pend_epoch  <= (eff_epoch > active_epoch) ? eff_epoch : active_epoch;
                            pend_domain <= in_req_id;
                            dbg_inv_cnt <= dbg_inv_cnt + 16'd1;
                        end
                        if (eff_epoch > active_epoch) active_epoch <= eff_epoch;
                        saved_cap_tail   <= in_token[127:0];
                        saved_cap_sealed <= in_cap_sealed;
                        saved_domain     <= in_req_id;

                        if (in_port == 8'd0) begin
                            p0_valid <= 1'b1;
                            p0_inv   <= 1'b0;
                            p0_val   <= in_value;
                            p0_epoch <= eff_epoch;
                            dirty    <= 1'b1;
                        end else if (in_port == 8'd1) begin
                            p1_valid <= 1'b1;
                            p1_inv   <= 1'b0;
                            p1_val   <= in_value;
                            p1_epoch <= eff_epoch;
                            dirty    <= 1'b1;
                        end else if (in_port == 8'd2) begin
                            cur_op   <= in_value[3:0];
                            dirty    <= 1'b1;
                        end
                    end
                end
            end else begin
                // 2. Pipeline advance & launch (when not preempted by ingress on same cycle)
                if (pipe_valid) begin
                    if (pipe_rem > 4'd0) begin
                        pipe_rem <= pipe_rem - 4'd1;
                    end else if (!tx_valid && !ctrl_busy) begin
                        pipe_valid <= 1'b0;
                        // Epoch consistency check: suppress stale result or stale error!
                        if (pipe_epoch == active_epoch) begin
                            if (pipe_is_err) begin
                                tx_valid       <= 1'b1;
                                out_cap_sealed <= 1'b0;
                                tx_tok         <= {`PE_SINK, 8'd0, `TTYPE_ERROR, pipe_domain, 8'h00, 16'd0, pipe_result, 128'd0};
                            end else begin
                                tx_valid       <= 1'b1;
                                out_cap_sealed <= saved_cap_sealed;
                                tx_tok         <= {OUT_DEST, OUT_PORT, `TTYPE_UINT64, pipe_domain, `FLAGS_REACTIVE_DATA, pipe_epoch, pipe_result, saved_cap_tail};
                                if (HOLD_UNTIL_PULL != 0) begin
                                    out_held  <= 1'b1;
                                    out_inv   <= 1'b0;
                                    out_epoch <= pipe_epoch;
                                end else begin
                                    if (PORT0_CONST == 0) p0_valid <= 1'b0;
                                    if (PORT1_CONST == 0) p1_valid <= 1'b0;
                                end
                            end
                        end else begin
                            dbg_stale_rej <= dbg_stale_rej + 16'd1;
                        end
                    end
                end else if (can_launch) begin
                    dirty        <= 1'b0;
                    active_epoch <= launch_ep;
                    pipe_valid   <= 1'b1;
                    pipe_rem     <= (LATENCY_CYCLES > 1) ? (LATENCY_CYCLES - 1) : 4'd0;
                    pipe_epoch   <= launch_ep;
                    pipe_domain  <= saved_domain;
                    pipe_is_err  <= alu_err;
                    pipe_result  <= alu_res;
                end
            end

            // 3. Drain pending control / error emissions into TX register
            if (!tx_valid || out_ready) begin
                if (pend_err) begin
                    pend_err       <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= 1'b0;
                    tx_tok         <= {`PE_SINK, 8'd0, `TTYPE_ERROR, pend_domain, 8'h00, 16'd0, pend_err_code, 128'd0};
                end else if (pend_inv) begin
                    pend_inv       <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= saved_cap_sealed;
                    tx_tok         <= {OUT_DEST, OUT_PORT, `TTYPE_NULL, pend_domain, `FLAGS_REACTIVE_INV, pend_epoch, 64'd0, saved_cap_tail};
                end else if (pend_drp) begin
                    pend_drp       <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= saved_cap_sealed;
                    tx_tok         <= {OUT_DEST, OUT_PORT, `TTYPE_NULL, pend_domain, `FLAGS_REACTIVE_DROP, pend_epoch, 64'd0, saved_cap_tail};
                end else if (pend_up0) begin
                    pend_up0       <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= saved_cap_sealed;
                    tx_tok         <= {UP0_DEST, UP0_PORT, `TTYPE_NULL, pend_domain, `FLAGS_REACTIVE_PULL, pend_epoch, 64'd0, saved_cap_tail};
                end else if (pend_up1) begin
                    pend_up1       <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= saved_cap_sealed;
                    tx_tok         <= {UP1_DEST, UP1_PORT, `TTYPE_NULL, pend_domain, `FLAGS_REACTIVE_PULL, pend_epoch, 64'd0, saved_cap_tail};
                end
            end
        end
    end

endmodule
