// Canonical 256-Bit Reactive Memory PE with Hardware Speculative Store Buffer (pe_reactive_mem_sb)
//
// Proves Priority 5 (controlled external side effects) directly in FPGA silicon:
//   - Port 0 = byte address (`[0x0000, 0x0080)`, 8-byte aligned -> 16 x 64-bit words)
//   - Port 1 = 64-bit write payload
//   - Port 2 = op (`0 = READ`, `1 = WRITE`)
//   - Port 3 = COMMIT / backward `REACTIVE_PULL` (epoch finality!)
//   - Mandatory `fluid_cap_check` with `CHECK_BOUNDS=1` + READ/WRITE rights + PID ownership!
//   - 1-entry hardware speculative store buffer (`sb_valid, sb_word, sb_data, sb_epoch` ~90 FFs):
//       * WRITE stages into store buffer WITHOUT touching `ram[]`!
//       * REACTIVE_PULL on port 3 commits `ram[sb_word] <= sb_data` atomically and sends
//         backward `REACTIVE_PULL` to upstream (e.g. `pe_reactive_branch` port 128)!
//       * REACTIVE_DROP / REACTIVE_INVALIDATE / newer-epoch overwrite clears `sb_valid <= 0`
//         in 1 clock cycle (ROLLBACK!) — committed `ram[]` is NEVER mutated by superseded epochs!

`include "reactive_defs.vh"
`include "pe_interface.vh"

module pe_reactive_mem_sb #(
    parameter [15:0] PE_ID        = `PE_ID_RMEM0,
    parameter [15:0] OUT_DEST     = `PE_SINK,
    parameter [7:0]  OUT_PORT     = 8'd0,
    parameter        HAS_UP1_ACK  = 1,
    parameter [15:0] UP1_DEST     = `PE_ID_RBRANCH0,
    parameter [7:0]  UP1_PORT     = 8'd128,
    parameter        ENFORCE_CAP  = 1
)(
    input  wire        clk,
    input  wire        rst_n,

    `PE_INPUT_PORTS,
    input  wire        in_cap_sealed,

    `PE_OUTPUT_PORTS,
    output reg         out_cap_sealed,

    output wire        dbg_busy,
    output reg  [15:0] dbg_commits,
    output reg  [15:0] dbg_rollbacks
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

    // Latched address (port 0, constant-retained across ops), data (port 1), op (port 2)
    reg         a_valid;
    reg  [31:0] a_addr;
    reg  [127:0] a_cap_tail;
    reg          a_cap_sealed;

    reg         d_valid;
    reg  [63:0] d_val;
    reg  [15:0] d_epoch;

    reg         op_valid;
    reg         op_is_write;
    reg  [15:0] op_epoch;
    reg  [7:0]  saved_domain;

    // Committed 16 x 64-bit RAM bank (only mutated on epoch-finality COMMIT!)
    reg  [63:0] ram [0:15];

    // 1-entry Hardware Speculative Store Buffer (~85 FFs!)
    reg         sb_valid;
    reg  [3:0]  sb_word;
    reg  [63:0] sb_data;
    reg  [15:0] sb_epoch;

    // Reactive output & pending control state
    reg         dirty;
    reg         out_held;
    reg  [15:0] out_epoch;
    reg  [15:0] active_epoch;
    reg                      tx_valid;
    reg  [`TOKEN_WIDTH-1:0]  tx_tok;
    reg                      pend_err, pend_up1;
    reg  [63:0]              pend_err_code;
    reg  [7:0]               pend_domain;
    reg  [15:0]              pend_epoch;

    // Ingress capability check (PID + provenance seal on every token)
    wire        in_cap_ok;
    wire [63:0] in_cap_err;
    fluid_cap_check #(
        .ENFORCE_CAP  (ENFORCE_CAP),
        .CHECK_BOUNDS (0)
    ) u_in_cap (
        .tok          (in_token),
        .cap_sealed   (in_cap_sealed),
        .req_rights   (`CAP_RIGHT_READ),
        .check_bounds (1'b0),
        .req_base     (32'd0),
        .req_len      (32'd0),
        .cap_ok       (in_cap_ok),
        .err_code     (in_cap_err)
    );

    // Memory access capability check (full 32-bit bounds + READ/WRITE rights on latched address cap!)
    wire [`TOKEN_WIDTH-1:0] mem_chk_tok = {128'd0, a_cap_tail};
    wire [7:0]  mem_req_rights = op_is_write ? `CAP_RIGHT_WRITE : `CAP_RIGHT_READ;
    wire        mem_cap_ok;
    wire [63:0] mem_cap_err;
    fluid_cap_check #(
        .ENFORCE_CAP  (ENFORCE_CAP),
        .CHECK_BOUNDS (1),
        .ADDR_W       (16)
    ) u_mem_cap (
        .tok          (mem_chk_tok),
        .cap_sealed   (a_cap_sealed),
        .req_rights   (mem_req_rights),
        .check_bounds (1'b1),
        .req_base     (a_addr),
        .req_len      (32'd8),
        .cap_ok       (mem_cap_ok),
        .err_code     (mem_cap_err)
    );

    wire addr_bad = (a_addr[2:0] != 3'd0) || (a_addr[31:7] != 25'd0); // 8-byte aligned, [0..128)
    wire op_ready = a_valid && op_valid && (!op_is_write || d_valid);
    wire [15:0] eff_epoch = in_has_ep ? in_epoch : (active_epoch + 16'd1);

    assign out_valid = tx_valid;
    assign out_token = tx_tok;
    assign dbg_busy  = tx_valid || pend_err || pend_up1 || (dirty && op_ready);
    assign in_ready  = !(pend_err || pend_up1);

    integer wi;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_valid       <= 1'b0;
            a_addr        <= 32'd0;
            a_cap_tail    <= 128'd0;
            a_cap_sealed  <= 1'b0;
            d_valid       <= 1'b0;
            d_val         <= 64'd0;
            d_epoch       <= 16'd0;
            op_valid      <= 1'b0;
            op_is_write   <= 1'b0;
            op_epoch      <= 16'd0;
            saved_domain  <= 8'd0;
            for (wi = 0; wi < 16; wi = wi + 1) ram[wi] <= 64'd0;
            sb_valid      <= 1'b0;
            sb_word       <= 4'd0;
            sb_data       <= 64'd0;
            sb_epoch      <= 16'd0;
            dirty         <= 1'b0;
            out_held      <= 1'b0;
            out_epoch     <= 16'd0;
            active_epoch  <= 16'd0;
            tx_valid      <= 1'b0;
            tx_tok        <= {`TOKEN_WIDTH{1'b0}};
            out_cap_sealed<= 1'b0;
            pend_err      <= 1'b0;
            pend_up1      <= 1'b0;
            pend_err_code <= 64'd0;
            pend_domain   <= 8'd0;
            pend_epoch    <= 16'd0;
            dbg_commits   <= 16'd0;
            dbg_rollbacks <= 16'd0;
        end else begin
            if (tx_valid && out_ready) begin
                tx_valid <= 1'b0;
            end

            // 1. Ingress
            if (in_valid && in_ready) begin
                if (!in_cap_ok) begin
                    pend_err      <= 1'b1;
                    pend_err_code <= in_cap_err;
                    pend_domain   <= in_req_id;
                end else if (in_is_pul) begin
                    // EPOCH FINALITY COMMIT!
                    if (!(in_has_ep && out_held && (in_epoch < out_epoch))) begin
                        if (sb_valid) begin
                            ram[sb_word] <= sb_data;
                            sb_valid     <= 1'b0;
                            dbg_commits  <= dbg_commits + 16'd1;
                        end
                        out_held <= 1'b0;
                        op_valid <= 1'b0;
                        if (d_valid) begin
                            d_valid <= 1'b0;
                            if (HAS_UP1_ACK != 0) begin
                                pend_up1    <= 1'b1;
                                pend_epoch  <= in_has_ep ? in_epoch : out_epoch;
                                pend_domain <= (in_req_id != 8'd0) ? in_req_id : saved_domain;
                            end
                        end
                    end
                end else if (in_is_drp || in_is_inv) begin
                    // 1-CYCLE SPECULATIVE STORE BUFFER ROLLBACK!
                    if (sb_valid) begin
                        sb_valid      <= 1'b0;
                        dbg_rollbacks <= dbg_rollbacks + 16'd1;
                    end
                    if (in_port == 8'd1) d_valid <= 1'b0;
                    if (in_port == 8'd2) op_valid <= 1'b0;
                    dirty    <= 1'b0;
                    out_held <= 1'b0;
                end else if (in_is_dat) begin
                    // Any new write/op before commit rolls back previous uncommitted speculative write
                    if (sb_valid && (in_port == 8'd1 || in_port == 8'd2)) begin
                        sb_valid      <= 1'b0;
                        dbg_rollbacks <= dbg_rollbacks + 16'd1;
                    end
                    if (eff_epoch > active_epoch) active_epoch <= eff_epoch;
                    saved_domain <= in_req_id;
                    if (in_port == 8'd0) begin
                        a_valid      <= 1'b1;
                        a_addr       <= in_value[31:0];
                        a_cap_tail   <= in_token[127:0];
                        a_cap_sealed <= in_cap_sealed;
                        if (op_valid) dirty <= 1'b1;
                    end else if (in_port == 8'd1) begin
                        d_valid <= 1'b1;
                        d_val   <= in_value;
                        d_epoch <= eff_epoch;
                        dirty   <= 1'b1;
                    end else if (in_port == 8'd2) begin
                        op_valid    <= 1'b1;
                        op_is_write <= in_value[0];
                        op_epoch    <= eff_epoch;
                        dirty       <= 1'b1;
                    end
                end
            end else if (dirty && op_ready && (!tx_valid || out_ready) && !pend_err && !pend_up1) begin
                dirty <= 1'b0;
                if (!mem_cap_ok) begin
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= 1'b0;
                    tx_tok         <= {`PE_SINK, 8'd0, `TTYPE_ERROR, saved_domain, 8'h00, 16'd0, mem_cap_err, 128'd0};
                end else if (addr_bad) begin
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= 1'b0;
                    tx_tok         <= {`PE_SINK, 8'd0, `TTYPE_ERROR, saved_domain, 8'h00, 16'd0, `ERR_OUT_OF_BOUNDS, 128'd0};
                end else if (op_is_write) begin
                    // Stage speculatively into store buffer (committed RAM untouched until REACTIVE_PULL!)
                    sb_valid       <= 1'b1;
                    sb_word        <= a_addr[6:3];
                    sb_data        <= d_val;
                    sb_epoch       <= active_epoch;
                    out_held       <= 1'b1;
                    out_epoch      <= active_epoch;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= a_cap_sealed;
                    tx_tok         <= {OUT_DEST, OUT_PORT, `TTYPE_UINT64, saved_domain, `FLAGS_REACTIVE_DATA, active_epoch, d_val, a_cap_tail};
                end else begin
                    // READ committed RAM (never leaks rolled-back speculative writes!)
                    out_held       <= 1'b1;
                    out_epoch      <= active_epoch;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= a_cap_sealed;
                    tx_tok         <= {OUT_DEST, OUT_PORT, `TTYPE_UINT64, saved_domain, `FLAGS_REACTIVE_DATA, active_epoch, ram[a_addr[6:3]], a_cap_tail};
                end
            end

            // Drain pending control/error tokens
            if (!tx_valid || out_ready) begin
                if (pend_err) begin
                    pend_err       <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= 1'b0;
                    tx_tok         <= {`PE_SINK, 8'd0, `TTYPE_ERROR, pend_domain, 8'h00, 16'd0, pend_err_code, 128'd0};
                end else if (pend_up1) begin
                    pend_up1       <= 1'b0;
                    tx_valid       <= 1'b1;
                    out_cap_sealed <= a_cap_sealed;
                    tx_tok         <= {UP1_DEST, UP1_PORT, `TTYPE_NULL, pend_domain, `FLAGS_REACTIVE_PULL, pend_epoch, 64'd0, a_cap_tail};
                end
            end
        end
    end

endmodule
