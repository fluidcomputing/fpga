// Canonical FLUID Hardware Capability Mint PE (pe_capmint, PE_ID = 16'hB000)
//
// Port-for-port compatible with emulator/src/pe/capmint.rs:
//   Port 0: base address  (TTYPE_UINT64, value[31:0] = base)
//   Port 1: bound address (TTYPE_UINT64, value[31:0] = bound, exclusive)
//   Port 2: rights flags  (TTYPE_UINT64, value[2:0]  = READ|WRITE|EXEC, max 3'h7)
//   Identity: `ingress_caller_pid` from the hardware ingress channel (token[31:16] is ignored!)
//
// Hardware Capability Mint Table Enforcement:
//   - Immutable hardware tenant partition table (PID 1..4) defines the maximum
//     address range [PART_BASE, PART_BOUND) each process is allowed to mint.
//   - PID 0 and unprovisioned PIDs are NEVER allowed to mint capabilities.
//   - `caller_pid` is latched exclusively from the hardware `ingress_caller_pid` port,
//     NEVER from the untrusted token payload, blocking cross-PID impersonation.
//   - Every legitimately minted capability is assigned a non-zero 16-bit hardware
//     LFSR nonce stored in `instance_id` (token[15:0]) and recorded in the internal
//     Minted Capability Table (`CAP_SLOTS` entries, unreadable/unwritable from outside).
//   - Emits `TTYPE_CAP_RESP` with hardware provenance bit `out_cap_sealed = 1'b1`.
//   - Provides a read-only combinational lookup (`lookup_tok -> lookup_sealed`)
//     for fabric ingress authentication: ONLY capabilities matching an active table
//     entry (including the 16-bit hardware nonce in `instance_id`) receive
//     `cap_sealed = 1'b1`. Self-certified, tampered, or blind-guessed (nonce=0)
//     capabilities receive `cap_sealed = 1'b0` and are rejected by every PE!
//   - Security Boundary Note: A 16-bit `instance_id` nonce fits inside the canonical
//     256-bit `token_defs.vh` wire layout (no 64/128-bit cryptographic MAC field),
//     blocking blind tuple guessing; it is NOT cryptographically resistant to
//     65,535-try online brute force within the same hardware-pinned PID partition.

`include "fluid_cap_defs.vh"
`include "pe_interface.vh"

module pe_capmint #(
    parameter [15:0] PE_ID      = `PE_ID_CAPMINT,
    parameter [15:0] OUT_DEST   = `PE_SINK,
    parameter [7:0]  OUT_PORT   = 8'd0,
    parameter        CAP_SLOTS  = 4,

    // Hardware root-of-trust per-PID memory partition bounds [base, bound)
    parameter [31:0] PID1_BASE  = 32'h0000_0000,
    parameter [31:0] PID1_BOUND = 32'h0080_0000,
    parameter [31:0] PID2_BASE  = 32'h0080_0000,
    parameter [31:0] PID2_BOUND = 32'h0100_0000,
    parameter [31:0] PID3_BASE  = 32'h0100_0000,
    parameter [31:0] PID3_BOUND = 32'h0180_0000,
    parameter [31:0] PID4_BASE  = 32'h0180_0000,
    parameter [31:0] PID4_BOUND = 32'h0200_0000
)(
    input  wire clk,
    input  wire rst_n,

    `PE_INPUT_PORTS,
    `PE_OUTPUT_PORTS,
    output reg  out_cap_sealed,

    // Hardware-authenticated ingress caller PID (never read from untrusted token[31:16]!)
    input  wire [15:0]             ingress_caller_pid,

    // Read-only fabric ingress authentication lookup (hardware-only capability table)
    //   lookup_is_link=0: host ingress (exact owner, base, bound, rights, AND 16-bit hardware nonce)
    //   lookup_is_link=1: inter-board PE_LINK ingress (hardware-pinned link_caller_pid, exact base/bound,
    //                     monotone rights attenuation (rights & ~tbl_rights)==0, ignores remote nonce)
    input  wire [`TOKEN_WIDTH-1:0] lookup_tok,
    input  wire                    lookup_is_link,
    input  wire [15:0]             link_caller_pid,
    output wire                    lookup_sealed,

    output wire dbg_busy,
    output wire dbg_cap_err
);

    // 3-port collector (24-bit bounds + hi_bad flag -> -48 FF, -64 LUT, frees PRIMARY clk tbl_bound!)
    reg        has_base, has_bound, has_rights;
    reg [23:0] reg_base, reg_bound;
    reg        reg_base_hi_bad, reg_bound_hi_bad;
    reg [2:0]  reg_rights;
    reg        reg_rights_bad;
    reg [7:0]  reg_req_id;
    reg [7:0]  reg_flags;
    reg [15:0] reg_caller_pid;

    // Minimal output handshake registers (reuses reg_* directly while out_valid_r holds in_ready=0 -> -99 FFs!)
    reg        chk_settle;
    reg        chk_pend;
    reg        mint_ok_r;
    reg [3:0]  mint_err_r;
    reg        out_valid_r;
    reg        out_is_ok_r;
    reg [3:0]  out_err_r;
    reg [15:0] reg_nonce;
    reg        err_sticky;

    // 16-bit maximal-period Galois LFSR (65,535 non-zero states -> never 0, 1 LUT4!)
    reg [15:0] lfsr_r;

    // Hardware-only Minted Capability Table (packed 1D vectors -> pure FFs, 0 RAM16SDP4 SSRAMs!)
    reg [CAP_SLOTS-1:0]    tbl_valid;
    reg [CAP_SLOTS*3-1:0]  tbl_rights;
    reg [CAP_SLOTS*16-1:0] tbl_owner;
    reg [CAP_SLOTS*24-1:0] tbl_base;
    reg [CAP_SLOTS*24-1:0] tbl_bound;
    reg [CAP_SLOTS*16-1:0] tbl_nonce;
    reg [2:0]              wr_ptr;

    // Combinational lookup for fabric ingress authentication (shared 0-ALU LUT XOR-OR match!)
    wire [7:0]  lk_tag       = `GET_CAP_TAG(lookup_tok);
    wire [7:0]  lk_rights    = `GET_CAP_RIGHTS(lookup_tok);
    wire [15:0] lk_owner     = `GET_OWNER_PID(lookup_tok);
    wire [31:0] lk_base      = `GET_CAP_BASE(lookup_tok);
    wire [31:0] lk_bound     = `GET_CAP_BOUND(lookup_tok);
    wire [15:0] lk_nonce     = lookup_tok[15:0];
    wire        lk_hi_nz     = (|lk_base[31:24]) || (|lk_bound[31:24]);
    wire [15:0] lk_exp_owner = lookup_is_link ? link_caller_pid : lk_owner;
    wire        lk_meta_ok   = !lk_hi_nz && (lk_tag == 8'h01) && (lk_rights[7:3] == 5'd0) &&
                               (!lookup_is_link || ((link_caller_pid != 16'd0) && (lk_owner == link_caller_pid) && (lk_rights[2:0] != 3'd0)));

    reg [CAP_SLOTS-1:0] lk_hit;
    integer s;
    reg [79:0] lk_diff;
    reg        lk_rights_ok;
    always @(*) begin
        for (s = 0; s < CAP_SLOTS; s = s + 1) begin
            lk_diff = {tbl_owner[s*16 +: 16] ^ lk_exp_owner,
                       tbl_base[s*24  +: 24] ^ lk_base[23:0],
                       tbl_bound[s*24 +: 24] ^ lk_bound[23:0],
                       lookup_is_link ? 16'd0 : (tbl_nonce[s*16 +: 16] ^ lk_nonce)};
            lk_rights_ok = lookup_is_link ? ((lk_rights[2:0] & ~tbl_rights[s*3 +: 3]) == 3'd0)
                                          : (lk_rights[2:0] == tbl_rights[s*3 +: 3]);
            lk_hit[s] = tbl_valid[s] && lk_meta_ok && lk_rights_ok && !(|lk_diff);
        end
    end
    assign lookup_sealed = (lk_hit != {CAP_SLOTS{1'b0}});

    // Hardware partition lookup for minting caller_pid (24-bit bounds support up to 16M beats = 256 MB!)
    reg        part_valid;
    reg [23:0] part_base;
    reg [23:0] part_bound;
    always @(*) begin
        case (reg_caller_pid)
            16'd1: begin part_valid = 1'b1; part_base = PID1_BASE[23:0]; part_bound = PID1_BOUND[23:0]; end
            16'd2: begin part_valid = 1'b1; part_base = PID2_BASE[23:0]; part_bound = PID2_BOUND[23:0]; end
            16'd3: begin part_valid = 1'b1; part_base = PID3_BASE[23:0]; part_bound = PID3_BOUND[23:0]; end
            16'd4: begin part_valid = 1'b1; part_base = PID4_BASE[23:0]; part_bound = PID4_BOUND[23:0]; end
            default: begin part_valid = 1'b0; part_base = 24'd0;         part_bound = 24'd0;           end
        endcase
    end

    wire [7:0] in_port   = `GET_PORT(in_token);
    wire all_present     = has_base && has_bound && has_rights;
    wire can_check       = all_present && !chk_settle && !chk_pend && (!out_valid_r || out_ready);

    // Mint validation checks (registered across chk_pend -> breaks compare -> tbl_*/CE!)
    wire mint_bad_pid    = !part_valid || (reg_caller_pid == 16'h0000);
    wire mint_bad_range  = !reg_base_hi_bad && !reg_bound_hi_bad && (reg_base >= reg_bound);
    wire mint_bad_rights = (reg_rights == 3'd0) || reg_rights_bad;
    wire mint_bad_oob    = part_valid && (reg_base_hi_bad || reg_bound_hi_bad ||
                                          (reg_base < part_base) || (reg_bound > part_bound));
    wire mint_ok         = !(mint_bad_pid || mint_bad_range || mint_bad_rights || mint_bad_oob);

    wire [3:0] mint_err_lo =
        mint_bad_pid    ? 4'hC :  // ERR_PROC_MISMATCH
        mint_bad_oob    ? 4'h3 :  // ERR_OUT_OF_BOUNDS
                          4'h1;   // ERR_INVALID_CAP

    assign in_ready    = !all_present && !chk_settle && !chk_pend && !out_valid_r;
    assign out_valid   = out_valid_r;
    assign out_token   = out_is_ok_r ? {
        OUT_DEST,                  // [255:240] destination
        OUT_PORT,                  // [239:232] port
        `TTYPE_CAP_RESP,           // [231:224] type_tag
        reg_req_id,                // [223:216] request_id
        reg_flags,                 // [215:208] flags
        16'd0,                     // [207:192] sequence_id
        {40'd0, reg_base},         // [191:128] value = base address
        8'h01,                     // [127:120] cap_tag = MEM
        {5'd0, reg_rights},        // [119:112] cap_rights
        {8'd0, reg_base},          // [111:80]  cap_base
        {8'd0, reg_bound},         // [79:48]   cap_bound
        reg_caller_pid,            // [47:32]   owner_pid
        reg_caller_pid,            // [31:16]   caller_pid
        reg_nonce                  // [15:0]    instance_id (16-bit hardware-minted nonce)
    } : {
        OUT_DEST,                  // [255:240] destination
        OUT_PORT,                  // [239:232] port
        `TTYPE_ERROR,              // [231:224] type_tag
        reg_req_id,                // [223:216] request_id
        reg_flags,                 // [215:208] flags
        16'd0,                     // [207:192] sequence_id
        {60'd0, out_err_r},        // [191:128] value = error code
        128'd0                     // [127:0]   zeroed on error (no nonce/cap leak!)
    };
    assign dbg_busy    = has_base || has_bound || has_rights || chk_settle || chk_pend || out_valid_r;
    assign dbg_cap_err = err_sticky;

    // Split CE across lo/hi halves (<64 FF loads each -> frees PRIMARY clock tbl_bound_209!)
    (* syn_keep = 1 *) wire tbl_we_a = chk_pend && mint_ok_r;
    (* syn_keep = 1 *) wire tbl_we_b = chk_pend && mint_ok_r;
    integer w;
    always @(posedge clk) begin
        if (tbl_we_a) begin
            for (w = 0; w < CAP_SLOTS; w = w + 1) begin
                if (wr_ptr == w[2:0]) begin
                    tbl_rights[w*3  +:  3] <= reg_rights;
                    tbl_owner[w*16  +: 16] <= reg_caller_pid;
                    tbl_base[w*24   +: 24] <= reg_base;
                end
            end
        end
        if (tbl_we_b) begin
            for (w = 0; w < CAP_SLOTS; w = w + 1) begin
                if (wr_ptr == w[2:0]) begin
                    tbl_bound[w*24  +: 24] <= reg_bound;
                    tbl_nonce[w*16  +: 16] <= lfsr_r;
                end
            end
            reg_nonce <= lfsr_r;
        end
        if (in_valid && in_ready) begin
            if (in_port == 8'd0) begin
                reg_base        <= in_token[`TOKEN_VALUE_LO + 23 : `TOKEN_VALUE_LO];
                reg_base_hi_bad <= (in_token[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO + 24] != 8'd0);
                reg_req_id      <= `GET_REQ_ID(in_token);
                reg_flags       <= `GET_FLAGS(in_token);
                reg_caller_pid  <= ingress_caller_pid;
            end else if (in_port == 8'd1) begin
                reg_bound        <= in_token[`TOKEN_VALUE_LO + 23 : `TOKEN_VALUE_LO];
                reg_bound_hi_bad <= (in_token[`TOKEN_VALUE_LO + 31 : `TOKEN_VALUE_LO + 24] != 8'd0);
            end else if (in_port == 8'd2) begin
                reg_rights     <= in_token[`TOKEN_VALUE_LO + 2 : `TOKEN_VALUE_LO];
                reg_rights_bad <= (in_token[`TOKEN_VALUE_HI : `TOKEN_VALUE_LO + 3] != 61'd0);
            end
        end
    end

    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            has_base       <= 1'b0;
            has_bound      <= 1'b0;
            has_rights     <= 1'b0;
            chk_settle     <= 1'b0;
            chk_pend       <= 1'b0;
            mint_ok_r      <= 1'b0;
            mint_err_r     <= 4'd0;
            out_valid_r    <= 1'b0;
            out_is_ok_r    <= 1'b0;
            out_err_r      <= 4'd0;
            out_cap_sealed <= 1'b0;
            err_sticky     <= 1'b0;
            lfsr_r         <= 16'hA53C;
            wr_ptr         <= 3'd0;
            for (i = 0; i < CAP_SLOTS; i = i + 1) begin
                tbl_valid[i] <= 1'b0;
            end
        end else begin
            lfsr_r <= {lfsr_r[14:0], lfsr_r[15] ^ lfsr_r[13] ^ lfsr_r[12] ^ lfsr_r[10]};
            if (out_valid_r && out_ready) begin
                out_valid_r    <= 1'b0;
                out_cap_sealed <= 1'b0;
            end

            // Stage 0: hold reg_base/bound/rights/caller_pid static for 2 full cycles (hardware-enforced 2-cycle settle)
            if (can_check) begin
                has_base   <= 1'b0;
                has_bound  <= 1'b0;
                has_rights <= 1'b0;
                chk_settle <= 1'b1;
            end

            // Stage 1: sample settled mint validation rules into registered chk_pend
            if (chk_settle) begin
                chk_settle <= 1'b0;
                chk_pend   <= 1'b1;
                mint_ok_r  <= mint_ok;
                mint_err_r <= mint_err_lo;
            end

            // Stage 2: commit capability table slot or emit TTYPE_ERROR
            if (chk_pend) begin
                chk_pend    <= 1'b0;
                out_valid_r <= 1'b1;
                if (mint_ok_r) begin
                    tbl_valid[wr_ptr] <= 1'b1;
                    wr_ptr            <= (wr_ptr + 3'd1 == CAP_SLOTS[2:0]) ? 3'd0 : (wr_ptr + 3'd1);

                    out_is_ok_r    <= 1'b1;
                    out_cap_sealed <= 1'b1;
                end else begin
                    err_sticky     <= 1'b1;
                    out_is_ok_r    <= 1'b0;
                    out_err_r      <= mint_err_r;
                    out_cap_sealed <= 1'b0;
                end
            end

            // Accept incoming port token
            if (in_valid && in_ready) begin
                if (in_port == 8'd0)      has_base   <= 1'b1;
                else if (in_port == 8'd1) has_bound  <= 1'b1;
                else if (in_port == 8'd2) has_rights <= 1'b1;
            end
        end
    end

endmodule
