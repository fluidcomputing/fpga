// FLUID-SmolLM2-135M Round-Robin Arbitrated 48x37 Multiply Service (tensor_mul_service)
// Parameterized N_PORTS (default 7: 0=RMSNORM, 1=LIN0, 2=LIN1, 3=LIN2, 4=ROPE, 5=ATTN, 6=SWIGLU)

module tensor_mul_service #(
    parameter N_PORTS = 7
)(
    input  wire                   clk,
    input  wire                   rst,

    input  wire [N_PORTS-1:0]     req_valid,
    output wire [N_PORTS-1:0]     req_ready,
    input  wire [N_PORTS*48-1:0]  req_a_flat,
    input  wire [N_PORTS*37-1:0]  req_b_flat,

    output reg  [N_PORTS-1:0]     resp_valid,
    output wire signed [63:0]     resp_res
);

    wire signed [47:0] req_a [0:N_PORTS-1];
    wire signed [36:0] req_b [0:N_PORTS-1];
    genvar g;
    generate
        for (g = 0; g < N_PORTS; g = g + 1) begin : g_unp
            assign req_a[g] = req_a_flat[g*48 +: 48];
            assign req_b[g] = req_b_flat[g*37 +: 37];
        end
    endgenerate

    reg  [N_PORTS-1:0] rr_mask;
    wire [N_PORTS-1:0] req_hi   = req_valid & rr_mask;
    wire [N_PORTS-1:0] req_use  = (|req_hi) ? req_hi : req_valid;
    wire [N_PORTS-1:0] grant_oh = req_use & (~req_use + {{(N_PORTS-1){1'b0}}, 1'b1});
    wire               grant_v  = |req_valid;
    reg  [2:0]         grant_id;
    integer            ai;
    always @(*) begin
        grant_id = 3'd0;
        for (ai = 0; ai < N_PORTS; ai = ai + 1)
            if (grant_oh[ai]) grant_id = ai[2:0];
    end
    wire [N_PORTS-1:0] next_rr_mask = ~({grant_oh[N_PORTS-2:0], 1'b0} - {{(N_PORTS-1){1'b0}}, 1'b1});

    reg                  arb_v;
    reg [2:0]            arb_id;
    (* syn_preserve = 1 *) reg [2:0] arb_id_a;
    (* syn_preserve = 1 *) reg [2:0] arb_id_b;
    reg [N_PORTS-1:0]    arb_oh;

    wire cur_valid  = |(req_valid & arb_oh);
    wire other_req  = |(req_valid & ~arb_oh);
    wire keep_grant = arb_v && cur_valid && !other_req;

    assign req_ready = arb_oh;

    reg                s0_v;
    reg signed [47:0]  s0_a;
    reg signed [36:0]  s0_b;

    reg [2:0] id_p0, id_p1, id_p2, id_p3;
    wire      mul_pre_done;
    wire      mul_done;

    tensor_shared_mul u_mul (
        .clk(clk), .rst(rst),
        .start(s0_v), .a(s0_a), .b(s0_b),
        .pre_done(mul_pre_done), .done(mul_done), .res(resp_res)
    );

    // Balanced 4:1 + narrow-port sign-extension mux (-44 LUTs on N_PORTS==4 where only Port 2 uses >32b!)
    localparam integer M1 = (1 < N_PORTS) ? 1 : 0;
    localparam integer M2 = (2 < N_PORTS) ? 2 : 0;
    localparam integer M3 = (3 < N_PORTS) ? 3 : 0;
    localparam integer M4 = (4 < N_PORTS) ? 4 : 0;
    localparam integer M5 = (5 < N_PORTS) ? 5 : 0;
    localparam integer M6 = (6 < N_PORTS) ? 6 : 0;
    localparam integer M7 = (7 < N_PORTS) ? 7 : 0;

    wire [31:0] lo4_a32 = arb_id_a[1] ? (arb_id_a[0] ? req_a[M3][31:0] : req_a[M2][31:0])
                                      : (arb_id_a[0] ? req_a[M1][31:0] : req_a[0][31:0]);
    wire [15:0] lo4_ahi = (N_PORTS == 4) ? ((arb_id_a[1:0] == 2'd2) ? req_a[M2][47:32] : {16{lo4_a32[31]}}) :
                          (arb_id_a[1] ? (arb_id_a[0] ? req_a[M3][47:32] : req_a[M2][47:32])
                                       : (arb_id_a[0] ? req_a[M1][47:32] : req_a[0][47:32]));
    wire signed [47:0] lo4_a = {lo4_ahi, lo4_a32};
    wire signed [47:0] hi4_a = (N_PORTS > 6) ?
                               (arb_id_a[1] ? (arb_id_a[0] ? req_a[M7] : req_a[M6])
                                            : (arb_id_a[0] ? req_a[M5] : req_a[M4])) :
                               (arb_id_a[0] ? req_a[M5] : req_a[M4]);
    wire signed [47:0] sel_a = (N_PORTS > 4) ? (arb_id_a[2] ? hi4_a : lo4_a) : lo4_a;

    wire [31:0] lo4_b32 = arb_id_b[1] ? (arb_id_b[0] ? req_b[M3][31:0] : req_b[M2][31:0])
                                      : (arb_id_b[0] ? req_b[M1][31:0] : req_b[0][31:0]);
    wire [4:0]  lo4_bhi = (N_PORTS == 4) ? ((arb_id_b[1:0] == 2'd2) ? req_b[M2][36:32] : {5{lo4_b32[31]}}) :
                          (arb_id_b[1] ? (arb_id_b[0] ? req_b[M3][36:32] : req_b[M2][36:32])
                                       : (arb_id_b[0] ? req_b[M1][36:32] : req_b[0][36:32]));
    wire signed [36:0] lo4_b = {lo4_bhi, lo4_b32};
    wire signed [36:0] hi4_b = (N_PORTS > 6) ?
                               (arb_id_b[1] ? (arb_id_b[0] ? req_b[M7] : req_b[M6])
                                            : (arb_id_b[0] ? req_b[M5] : req_b[M4])) :
                               (arb_id_b[0] ? req_b[M5] : req_b[M4]);
    wire signed [36:0] sel_b = (N_PORTS > 4) ? (arb_id_b[2] ? hi4_b : lo4_b) : lo4_b;

    always @(posedge clk) begin
        s0_a <= sel_a;
        s0_b <= sel_b;
    end

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            rr_mask    <= {N_PORTS{1'b1}};
            arb_v      <= 1'b0;
            arb_id     <= 3'd0;
            arb_id_a   <= 3'd0;
            arb_id_b   <= 3'd0;
            arb_oh     <= {N_PORTS{1'b0}};
            s0_v       <= 1'b0;
            id_p0      <= 3'd0;
            id_p1      <= 3'd0;
            id_p2      <= 3'd0;
            id_p3      <= 3'd0;
            resp_valid <= {N_PORTS{1'b0}};
        end else begin
            if (keep_grant) begin
                arb_v <= 1'b1;
            end else if (!arb_v && grant_v) begin
                arb_v    <= 1'b1;
                arb_id   <= grant_id;
                arb_id_a <= grant_id;
                arb_id_b <= grant_id;
                arb_oh   <= grant_oh;
                rr_mask  <= next_rr_mask;
            end else begin
                arb_v  <= 1'b0;
                arb_oh <= {N_PORTS{1'b0}};
            end

            s0_v  <= arb_v && cur_valid;
            id_p0 <= arb_id;

            id_p1 <= id_p0;
            id_p2 <= id_p1;
            id_p3 <= id_p2;

            resp_valid <= mul_pre_done ? ({{(N_PORTS-1){1'b0}}, 1'b1} << id_p3) : {N_PORTS{1'b0}};
        end
    end

endmodule
