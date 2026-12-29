`timescale 1ns/1ps
`include "reactive_defs.vh"

module tb_reactive_fabric;

    reg clk = 1'b0;
    always #18.5 clk = ~clk; // ~27 MHz

    reg         rst_n = 1'b0;
    reg [255:0] host_tok = 256'd0;
    reg         host_val = 1'b0;
    wire        host_rdy;

    wire [255:0] sink_tok;
    wire         sink_val;
    reg          sink_rdy = 1'b1;

    wire         dbg_busy, dbg_cap_err;
    wire [31:0]  dbg_hop_cnt;
    wire [15:0]  dbg_stale_rej, dbg_inv_cnt, dbg_cancel_cnt;
    wire [15:0]  dbg_sb_commits, dbg_sb_rollbacks, dbg_branch_retracts;

    fluid_reactive_fabric #(.HOST_CALLER_PID(16'd1)) uut (
        .clk                 (clk),
        .rst_n               (rst_n),
        .host_in_token       (host_tok),
        .host_in_valid       (host_val),
        .host_in_ready       (host_rdy),
        .sink_out_token      (sink_tok),
        .sink_out_valid      (sink_val),
        .sink_out_ready      (sink_rdy),
        .dbg_busy            (dbg_busy),
        .dbg_cap_err         (dbg_cap_err),
        .dbg_hop_cnt         (dbg_hop_cnt),
        .dbg_stale_rej       (dbg_stale_rej),
        .dbg_inv_cnt         (dbg_inv_cnt),
        .dbg_cancel_cnt      (dbg_cancel_cnt),
        .dbg_sb_commits      (dbg_sb_commits),
        .dbg_sb_rollbacks    (dbg_sb_rollbacks),
        .dbg_branch_retracts (dbg_branch_retracts)
    );

    // Capture SINK tokens into small TB ring buffer
    reg [255:0] cap_q [0:31];
    integer     q_wr = 0, q_rd = 0;

    always @(posedge clk) begin
        if (rst_n && sink_val && sink_rdy) begin
            cap_q[q_wr & 31] <= sink_tok;
            q_wr <= q_wr + 1;
        end
    end

    integer fails = 0;
    reg [127:0] minted_rw_cap;
    reg [127:0] minted_ro_cap;
    reg [255:0] got_tok;

    task send_tok;
        input [255:0] t;
        begin
            @(posedge clk);
            host_tok <= t;
            host_val <= 1'b1;
            @(posedge clk);
            while (!host_rdy) @(posedge clk);
            host_val <= 1'b0;
        end
    endtask

    task wait_cycles;
        input integer n;
        integer k;
        begin
            for (k = 0; k < n; k = k + 1) @(posedge clk);
        end
    endtask

    task pop_tok;
        output [255:0] t;
        integer guard;
        begin
            guard = 0;
            while (q_rd == q_wr && guard < 200) begin
                @(posedge clk);
                guard = guard + 1;
            end
            if (q_rd == q_wr) begin
                $display("[FAIL] Timeout waiting for SINK token!");
                fails = fails + 1;
                t = 256'd0;
            end else begin
                t = cap_q[q_rd & 31];
                q_rd = q_rd + 1;
            end
        end
    endtask

    function [255:0] mk_tok;
        input [15:0]  dest;
        input [7:0]   port;
        input [7:0]   ttype;
        input [7:0]   req_id;
        input [7:0]   flags;
        input [15:0]  epoch;
        input [63:0]  val;
        input [127:0] cap_tail;
        begin
            mk_tok = {dest, port, ttype, req_id, flags, epoch, val, cap_tail};
        end
    endfunction

    initial begin
        $display("=== Canonical 256-Bit Reactive FLUID RTL Verification ===");
        rst_n = 1'b0;
        wait_cycles(5);
        rst_n = 1'b1;
        wait_cycles(2);

        // ------------------------------------------------------------------
        // TEST 1: Red-team self-certified (unminted) token rejected + zeroed [127:0]
        // ------------------------------------------------------------------
        send_tok(mk_tok(`PE_ID_RALU0, 8'd0, `TTYPE_UINT64, 8'd1, `FLAGS_REACTIVE_DATA, 16'd1, 64'd10,
                        {8'h01, 8'h07, 32'h0, 32'h80, 16'd1, 16'd1, 16'hBEEF}));
        pop_tok(got_tok);
        if (`GET_TYPE(got_tok) == `TTYPE_ERROR && `GET_VALUE(got_tok) == `ERR_INVALID_CAP && got_tok[127:0] == 128'd0)
            $display("[PASS] T1: Unminted/forged token rejected with ERR_INVALID_CAP & zeroed [127:0]");
        else begin
            $display("[FAIL] T1: got type=%h val=%h tail=%h", `GET_TYPE(got_tok), `GET_VALUE(got_tok), got_tok[127:0]);
            fails = fails + 1;
        end

        // ------------------------------------------------------------------
        // TEST 2: Mint PID 1 R|W|X capability [0x0000, 0x0080) via pe_capmint (0xB000)
        // ------------------------------------------------------------------
        send_tok(mk_tok(`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd1, 8'h00, 16'd0, 64'h0000_0000, 128'd0));
        send_tok(mk_tok(`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd1, 8'h00, 16'd0, 64'h0000_0080, 128'd0));
        send_tok(mk_tok(`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd1, 8'h00, 16'd0, 64'h0000_0007, 128'd0));
        pop_tok(got_tok);
        minted_rw_cap = got_tok[127:0];
        if (`GET_TYPE(got_tok) == `TTYPE_CAP_RESP && minted_rw_cap[15:0] != 16'd0)
            $display("[PASS] T2: pe_capmint minted PID1 R|W|X cap with non-zero LFSR nonce 0x%04h", minted_rw_cap[15:0]);
        else begin
            $display("[FAIL] T2: capmint failed type=%h tail=%h", `GET_TYPE(got_tok), minted_rw_cap);
            fails = fails + 1;
        end

        // ------------------------------------------------------------------
        // TEST 3: WaitAll(0x7100) -> 8-cycle ReactiveAlu(0x1000) mid-flight cancellation!
        // ------------------------------------------------------------------
        // Epoch 1: (10 + 20) enters 8-cycle pipeline -> before it finishes, overwrite port 0 = 50 (epoch 2)!
        send_tok(mk_tok(`PE_ID_RWAIT0, 8'd0, `TTYPE_UINT64, 8'd2, `FLAGS_REACTIVE_DATA, 16'd1, 64'd10, minted_rw_cap));
        send_tok(mk_tok(`PE_ID_RWAIT0, 8'd1, `TTYPE_UINT64, 8'd2, `FLAGS_REACTIVE_DATA, 16'd1, 64'd20, minted_rw_cap));
        wait_cycles(6); // WaitAll forwarded (10,20); ReactiveAlu is mid-flight inside 12-cycle pipe!
        send_tok(mk_tok(`PE_ID_RWAIT0, 8'd0, `TTYPE_UINT64, 8'd2, `FLAGS_REACTIVE_DATA, 16'd2, 64'd50, minted_rw_cap));
        pop_tok(got_tok);
        if (`GET_TYPE(got_tok) == `TTYPE_UINT64 && `GET_SEQ_ID(got_tok) == 16'd2 && `GET_VALUE(got_tok) == 64'd70)
            $display("[PASS] T3: Mid-flight epoch 1 (30) cancelled; ONLY epoch 2 = 70 emitted (cancels=%0d)", dbg_cancel_cnt);
        else begin
            $display("[FAIL] T3: expected epoch 2 val 70, got type=%h ep=%0d val=%0d", `GET_TYPE(got_tok), `GET_SEQ_ID(got_tok), `GET_VALUE(got_tok));
            fails = fails + 1;
        end

        // ------------------------------------------------------------------
        // TEST 4: Unconsumed-output invalidation -> emits REACTIVE_INVALIDATE + recomputes 120!
        // ------------------------------------------------------------------
        send_tok(mk_tok(`PE_ID_RWAIT0, 8'd0, `TTYPE_UINT64, 8'd2, `FLAGS_REACTIVE_DATA, 16'd3, 64'd100, minted_rw_cap));
        pop_tok(got_tok);
        if (`IS_R_INV(got_tok))
            $display("[PASS] T4a: Unconsumed output emitted REACTIVE_INVALIDATE (epoch %0d)", `GET_SEQ_ID(got_tok));
        else begin
            $display("[FAIL] T4a: expected INVALIDATE, got flags=%h val=%0d", `GET_FLAGS(got_tok), `GET_VALUE(got_tok));
            fails = fails + 1;
        end
        pop_tok(got_tok);
        if (`GET_TYPE(got_tok) == `TTYPE_UINT64 && `GET_SEQ_ID(got_tok) == 16'd3 && `GET_VALUE(got_tok) == 64'd120)
            $display("[PASS] T4b: Recomputed epoch 3 = 120 cleanly");
        else begin
            $display("[FAIL] T4b: expected 120, got ep=%0d val=%0d", `GET_SEQ_ID(got_tok), `GET_VALUE(got_tok));
            fails = fails + 1;
        end

        // Stale epoch 1 token directly to ReactiveAlu -> silently rejected!
        send_tok(mk_tok(`PE_ID_RALU0, 8'd0, `TTYPE_UINT64, 8'd2, `FLAGS_REACTIVE_DATA, 16'd1, 64'd999, minted_rw_cap));
        wait_cycles(15);
        if (q_rd == q_wr && dbg_stale_rej >= 16'd1)
            $display("[PASS] T4c: Stale epoch 1 rejected cleanly (stale_rej=%0d)", dbg_stale_rej);
        else begin
            $display("[FAIL] T4c: stale token not rejected (q=%0d/%0d stale=%0d)", q_rd, q_wr, dbg_stale_rej);
            fails = fails + 1;
        end

        // Backward REACTIVE_PULL on ReactiveAlu:3 releases WaitAll inputs
        send_tok(mk_tok(`PE_ID_RALU0, 8'd3, `TTYPE_NULL, 8'd2, `FLAGS_REACTIVE_PULL, 16'd3, 64'd0, minted_rw_cap));
        wait_cycles(20);

        // ------------------------------------------------------------------
        // TEST 5: ReactiveBranch(0x2000) -> ReactiveMemory(0x3000) Speculative Store Buffer Rollback & Commit!
        // ------------------------------------------------------------------
        // Set mem0 address = 0x0000 and op = WRITE (1)
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd0, `TTYPE_PTR,    8'd3, `FLAGS_REACTIVE_DATA, 16'd1, 64'h0000, minted_rw_cap));
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd2, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd1, 64'd1,    minted_rw_cap));
        // Branch epoch 1: cond=1 (true), data=0xDEAD -> stages 0xDEAD speculatively in mem0!
        send_tok(mk_tok(`PE_ID_RBRANCH0, 8'd0, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd1, 64'd1,      minted_rw_cap));
        send_tok(mk_tok(`PE_ID_RBRANCH0, 8'd1, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd1, 64'hDEAD,   minted_rw_cap));
        pop_tok(got_tok);
        if (`GET_PORT(got_tok) == 8'd1 && `GET_VALUE(got_tok) == 64'hDEAD)
            $display("[PASS] T5a: Branch true-path staged speculative write 0xDEAD in store buffer");
        else begin
            $display("[FAIL] T5a: expected port 1 0xDEAD, got port=%0d val=%h", `GET_PORT(got_tok), `GET_VALUE(got_tok));
            fails = fails + 1;
        end

        // Branch epoch 2: flip cond=0 (false), data=777 -> retracts mem0 (ROLLBACK!) & routes 777 to SINK:2!
        send_tok(mk_tok(`PE_ID_RBRANCH0, 8'd0, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd2, 64'd0,    minted_rw_cap));
        send_tok(mk_tok(`PE_ID_RBRANCH0, 8'd1, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd2, 64'd777,  minted_rw_cap));
        pop_tok(got_tok);
        if (`GET_PORT(got_tok) == 8'd2 && `GET_VALUE(got_tok) == 64'd777 && dbg_sb_rollbacks == 16'd1 && dbg_branch_retracts == 16'd1)
            $display("[PASS] T5b: Branch flip retracted mem0 (rollbacks=%0d retracts=%0d) & routed 777 to SINK:2", dbg_sb_rollbacks, dbg_branch_retracts);
        else begin
            $display("[FAIL] T5b: port=%0d val=%0d rb=%0d ret=%0d", `GET_PORT(got_tok), `GET_VALUE(got_tok), dbg_sb_rollbacks, dbg_branch_retracts);
            fails = fails + 1;
        end

        // Epoch 3: READ mem0[0x0000] -> MUST be 0 (0xDEAD rolled back cleanly!)
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd2, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd3, 64'd0, minted_rw_cap));
        pop_tok(got_tok);
        if (`GET_PORT(got_tok) == 8'd1 && `GET_VALUE(got_tok) == 64'd0)
            $display("[PASS] T5c: Committed RAM untouched (READ = 0; speculative 0xDEAD rolled back!)");
        else begin
            $display("[FAIL] T5c: expected 0, got %h", `GET_VALUE(got_tok));
            fails = fails + 1;
        end
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd3, `TTYPE_NULL, 8'd3, `FLAGS_REACTIVE_PULL, 16'd3, 64'd0, minted_rw_cap));
        wait_cycles(10);

        // Epoch 4: flip cond=1, data=0xCAFE -> branch retracts false-path (SINK:2 DROP!) + stages 0xCAFE -> COMMIT via PULL!
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd2, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd4, 64'd1,    minted_rw_cap));
        send_tok(mk_tok(`PE_ID_RBRANCH0, 8'd0, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd4, 64'd1,    minted_rw_cap));
        send_tok(mk_tok(`PE_ID_RBRANCH0, 8'd1, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd4, 64'hCAFE, minted_rw_cap));
        pop_tok(got_tok); // SINK:2 REACTIVE_DROP (false branch retracted!)
        if (`GET_PORT(got_tok) == 8'd2 && `IS_R_DROP(got_tok))
            $display("[PASS] T5d-pre: Flipping false->true retracted SINK:2 via REACTIVE_DROP");
        else begin
            $display("[FAIL] T5d-pre: expected SINK:2 REACTIVE_DROP, got port=%0d flags=%h", `GET_PORT(got_tok), `GET_FLAGS(got_tok));
            fails = fails + 1;
        end
        pop_tok(got_tok); // mem0 write-ack 0xCAFE
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd3, `TTYPE_NULL, 8'd3, `FLAGS_REACTIVE_PULL, 16'd4, 64'd0, minted_rw_cap));
        wait_cycles(15);
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd2, `TTYPE_UINT64, 8'd3, `FLAGS_REACTIVE_DATA, 16'd5, 64'd0, minted_rw_cap));
        pop_tok(got_tok);
        if (`GET_VALUE(got_tok) == 64'hCAFE && dbg_sb_commits == 16'd1)
            $display("[PASS] T5d: COMMIT-on-PULL persisted 0xCAFE to committed RAM (commits=%0d, hops=%0d)", dbg_sb_commits, dbg_hop_cnt);
        else begin
            $display("[FAIL] T5d: expected 0xCAFE commits=1, got val=%h commits=%0d", `GET_VALUE(got_tok), dbg_sb_commits);
            fails = fails + 1;
        end
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd3, `TTYPE_NULL, 8'd3, `FLAGS_REACTIVE_PULL, 16'd5, 64'd0, minted_rw_cap));
        wait_cycles(10);

        // ------------------------------------------------------------------
        // TEST 6: Mint READ-ONLY cap (rights=0x01) -> WRITE rejected with ERR_RIGHTS_DENIED & zeroed [127:0]
        // ------------------------------------------------------------------
        send_tok(mk_tok(`PE_ID_CAPMINT, 8'd0, `TTYPE_UINT64, 8'd4, 8'h00, 16'd0, 64'h0000_0000, 128'd0));
        send_tok(mk_tok(`PE_ID_CAPMINT, 8'd1, `TTYPE_UINT64, 8'd4, 8'h00, 16'd0, 64'h0000_0080, 128'd0));
        send_tok(mk_tok(`PE_ID_CAPMINT, 8'd2, `TTYPE_UINT64, 8'd4, 8'h00, 16'd0, 64'h0000_0001, 128'd0));
        pop_tok(got_tok);
        minted_ro_cap = got_tok[127:0];

        send_tok(mk_tok(`PE_ID_RMEM0, 8'd0, `TTYPE_PTR,    8'd4, `FLAGS_REACTIVE_DATA, 16'd6, 64'h0000, minted_ro_cap));
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd1, `TTYPE_UINT64, 8'd4, `FLAGS_REACTIVE_DATA, 16'd6, 64'hBAD1, minted_ro_cap));
        send_tok(mk_tok(`PE_ID_RMEM0, 8'd2, `TTYPE_UINT64, 8'd4, `FLAGS_REACTIVE_DATA, 16'd6, 64'd1,    minted_ro_cap));
        pop_tok(got_tok);
        if (`GET_TYPE(got_tok) == `TTYPE_ERROR && `GET_VALUE(got_tok) == `ERR_RIGHTS_DENIED && got_tok[127:0] == 128'd0)
            $display("[PASS] T6: READ-ONLY capability blocked WRITE with ERR_RIGHTS_DENIED & zeroed [127:0]");
        else begin
            $display("[FAIL] T6: expected ERR_RIGHTS_DENIED, got type=%h val=%h tail=%h", `GET_TYPE(got_tok), `GET_VALUE(got_tok), got_tok[127:0]);
            fails = fails + 1;
        end

        if (fails == 0)
            $display("=== ALL REACTIVE FLUID RTL SIMULATION TESTS PASSED (0 failures) ===");
        else
            $display("=== REACTIVE FLUID RTL SIMULATION FAILED (%0d failures) ===", fails);
        $finish;
    end

endmodule
