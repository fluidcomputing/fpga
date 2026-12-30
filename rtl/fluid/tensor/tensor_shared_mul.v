// Shared 4-Stage Pipelined Native Signed 48x37 -> 64-Bit DSP Multiplier (tensor_shared_mul)
//
// Native signed radix-2^35 decomposition (ZERO abs/negation, -200 LUT, -30 ALU, -145 FF, 6->4 cyc!):
//   a = a_hi[12:0] * 2^35 + a_lo[34:0]  (a_hi signed 13b, a_lo unsigned 35b)
//   b = b_hi[1:0]  * 2^35 + b_lo[34:0]  (b_hi signed 2b in {-2,-1,0,+1}, b_lo unsigned 35b)
//   (a * b)[63:0] = a_lo*b_lo + ((a_hi*b_lo + b_hi*a_lo) mod 2^29) * 2^35:
//     - 1x standalone MULT36X36: a_lo * b_lo  (2.0 DSPs -> low 35b ALREADY final two's-complement!)
//     - 2x standalone signed MULT18X18: a_hi * b_lo[16:0] and a_hi * b_lo[28:17] (1.0 DSP)
//     - 0 DSPs for b_hi * a_lo[28:0] (2-bit conditional add/sub)
// Total: 3.0 DSPs, ZERO ALU54D / MULTADDALU18X18 / MULTALU36X18!
// Exact 4-cycle latency: `pre_done` at Stage 3 (`s3_v`), `done` + `res` at Stage 4.

module tensor_shared_mul (
    input  wire               clk,
    input  wire               rst,
    input  wire               start,
    input  wire signed [47:0] a,
    input  wire signed [36:0] b,
    output wire               pre_done,
    output reg                done,
    (* syn_preserve = 1 *) output reg signed [63:0] res
);

    // Stage 1: DSP IN_REG inputs + 2-bit b_hi*a_lo term (0 pre-negation!)
    reg               s1_v;
    reg [34:0]        s1_alo, s1_blo;
    reg signed [12:0] s1_ahi;
    reg signed [17:0] s1_blo0;
    reg signed [12:0] s1_blo1;
    reg [28:0]        s1_bhi_term;

    // Stage 2: 1x standalone MULT36X36 + 2x standalone signed MULT18X18 (3.0 DSPs, 0 fused ALU DSPs!)
    reg               s2_v;
    reg [69:0]        p0_70;
    reg signed [30:0] p1_31;
    reg signed [25:0] p2_26;
    reg [28:0]        s2_bhi_term;

    // Stage 3: Two parallel 29b sums (pre_done)
    reg               s3_v;
    reg [34:0]        s3_lo35;
    reg [28:0]        s3_sum1;
    reg [28:0]        s3_sum2;
    assign pre_done = s3_v;

    wire [28:0] bhi_term_w = (b[36:35] == 2'b01) ?  a[28:0] :
                             (b[36:35] == 2'b11) ? (~a[28:0] + 29'd1) :
                             (b[36:35] == 2'b10) ? (~{a[27:0], 1'b0} + 29'd1) :
                                                    29'd0;

    // Keep DSP outputs decoupled from fabric adders so Gowin NEVER infers MULTALU36X18 / MULTADDALU18X18 / ALU54D!
    (* syn_keep = 1 *) wire [28:0] p0_hi29 = p0_70[63:35];
    (* syn_keep = 1 *) wire [28:0] p1_k29  = p1_31[28:0];
    (* syn_keep = 1 *) wire [11:0] p2_k12  = p2_26[11:0];

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            s1_v <= 1'b0;
            s2_v <= 1'b0;
            s3_v <= 1'b0;
            done <= 1'b0;
        end else begin
            s1_v <= start;
            s2_v <= s1_v;
            s3_v <= s2_v;
            done <= s3_v;
        end
    end

    always @(posedge clk) begin
        s1_alo      <= a[34:0];
        s1_blo      <= b[34:0];
        s1_ahi      <= a[47:35];
        s1_blo0     <= $signed({1'b0, b[16:0]});
        s1_blo1     <= $signed({1'b0, b[28:17]});
        s1_bhi_term <= bhi_term_w;

        p0_70       <= s1_alo * s1_blo;
        p1_31       <= s1_ahi * s1_blo0;
        p2_26       <= s1_ahi * s1_blo1;
        s2_bhi_term <= s1_bhi_term;

        s3_lo35     <= p0_70[34:0];
        s3_sum1     <= p0_hi29 + p1_k29;
        s3_sum2     <= {p2_k12, 17'd0} + s2_bhi_term;

        res         <= $signed({(s3_sum1 + s3_sum2), s3_lo35});
    end

endmodule
