// FLUID Single Button Input Processing Element
// Generates a token when button is pressed
//
// Simpler than pe_button - handles only one button

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_button_single #(
    parameter [15:0] PE_ID       = 16'hD000,
    parameter [15:0] OUT_DEST    = 16'hFFFF,
    parameter [7:0]  OUT_PORT    = 8'd0,
    parameter        DEBOUNCE_MS = 20,
    parameter        CLK_FREQ_HZ = 27000000
)(
    input  wire clk,
    input  wire rst_n,

    // Button input (active-low)
    input  wire button_n,

    // Token output
    output reg  [`TOKEN_WIDTH-1:0] out_token,
    output reg                     out_valid,
    input  wire                    out_ready,

    // Debug
    output wire dbg_pressed
);

    localparam DEBOUNCE_CYCLES = (CLK_FREQ_HZ / 1000) * DEBOUNCE_MS;
    localparam CNT_WIDTH = $clog2(DEBOUNCE_CYCLES + 1);

    // Synchronizer
    reg btn_sync1, btn_sync2;
    reg btn_stable;
    reg btn_prev;
    reg [CNT_WIDTH-1:0] debounce_cnt;
    reg pending;

    // Synchronize button input
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            btn_sync1 <= 1'b0;
            btn_sync2 <= 1'b0;
        end else begin
            btn_sync1 <= ~button_n;  // Invert: pressed = high
            btn_sync2 <= btn_sync1;
        end
    end

    // Debounce
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            btn_stable <= 1'b0;
            debounce_cnt <= 0;
        end else begin
            if (btn_sync2 != btn_stable) begin
                if (debounce_cnt >= DEBOUNCE_CYCLES - 1) begin
                    btn_stable <= btn_sync2;
                    debounce_cnt <= 0;
                end else begin
                    debounce_cnt <= debounce_cnt + 1;
                end
            end else begin
                debounce_cnt <= 0;
            end
        end
    end

    // Edge detection
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            btn_prev <= 1'b0;
            pending <= 1'b0;
        end else begin
            btn_prev <= btn_stable;
            // Set pending on rising edge
            if (btn_stable && !btn_prev) begin
                pending <= 1'b1;
            end
            // Clear pending when token sent
            if (out_valid && out_ready) begin
                pending <= 1'b0;
            end
        end
    end

    // Output token generation
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_token <= {`TOKEN_WIDTH{1'b0}};
            out_valid <= 1'b0;
        end else begin
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
            end else if (!out_valid && pending) begin
                out_token <= {`TOKEN_WIDTH{1'b0}};
                out_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUT_DEST;
                out_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUT_PORT;
                out_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                out_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= 64'd1;  // Trigger value
                out_valid <= 1'b1;
            end
        end
    end

    assign dbg_pressed = btn_stable;

endmodule
