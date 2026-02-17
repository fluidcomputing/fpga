// FLUID Button Input Processing Element
// Generates tokens when buttons are pressed
// PE ID: Configurable (default 0xD000 - Input class)
//
// Features:
// - Debounced button inputs
// - Edge detection (one token per press)
// - Configurable destination PE and port
// - Token value = button index (0-4)

`include "token_defs.vh"
`include "pe_interface.vh"

module pe_button #(
    parameter [15:0] PE_ID       = 16'hD000,  // Input source class
    parameter [15:0] OUTPUT_DEST = `PE_ID_SINK,
    parameter [7:0]  OUTPUT_PORT = 8'd0,
    parameter        NUM_BUTTONS = 5,
    parameter        DEBOUNCE_MS = 20,        // Debounce time in ms
    parameter        CLK_FREQ_HZ = 27000000   // 27 MHz default
)(
    input  wire clk,
    input  wire rst_n,

    // Button inputs (directly active-low from hardware)
    input  wire [NUM_BUTTONS-1:0] buttons_n,

    // Token output (to router)
    output reg  [`TOKEN_WIDTH-1:0] out_token,
    output reg                     out_valid,
    input  wire                    out_ready,

    // Debug
    output wire [NUM_BUTTONS-1:0] dbg_pressed
);

    // Debounce counter width
    localparam DEBOUNCE_CYCLES = (CLK_FREQ_HZ / 1000) * DEBOUNCE_MS;
    localparam CNT_WIDTH = $clog2(DEBOUNCE_CYCLES + 1);

    // Per-button state
    reg [NUM_BUTTONS-1:0] btn_sync1, btn_sync2;  // Synchronizers
    reg [NUM_BUTTONS-1:0] btn_stable;            // Debounced state
    reg [NUM_BUTTONS-1:0] btn_prev;              // Previous state for edge detect
    reg [CNT_WIDTH-1:0]   debounce_cnt [0:NUM_BUTTONS-1];

    // Output FIFO (simple 1-deep buffer per button)
    reg [NUM_BUTTONS-1:0] pending;
    reg [2:0] next_btn;  // Which button to output next

    integer i;

    // Synchronize button inputs (active-low to active-high)
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            btn_sync1 <= {NUM_BUTTONS{1'b0}};
            btn_sync2 <= {NUM_BUTTONS{1'b0}};
        end else begin
            btn_sync1 <= ~buttons_n;  // Invert: pressed = high
            btn_sync2 <= btn_sync1;
        end
    end

    // Debounce each button
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            btn_stable <= {NUM_BUTTONS{1'b0}};
            for (i = 0; i < NUM_BUTTONS; i = i + 1) begin
                debounce_cnt[i] <= 0;
            end
        end else begin
            for (i = 0; i < NUM_BUTTONS; i = i + 1) begin
                if (btn_sync2[i] != btn_stable[i]) begin
                    // Button changed, start/continue counting
                    if (debounce_cnt[i] >= DEBOUNCE_CYCLES - 1) begin
                        btn_stable[i] <= btn_sync2[i];
                        debounce_cnt[i] <= 0;
                    end else begin
                        debounce_cnt[i] <= debounce_cnt[i] + 1;
                    end
                end else begin
                    debounce_cnt[i] <= 0;
                end
            end
        end
    end

    // Edge detection - detect rising edge (button press)
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            btn_prev <= {NUM_BUTTONS{1'b0}};
            pending <= {NUM_BUTTONS{1'b0}};
        end else begin
            btn_prev <= btn_stable;
            // Set pending on rising edge
            for (i = 0; i < NUM_BUTTONS; i = i + 1) begin
                if (btn_stable[i] && !btn_prev[i]) begin
                    pending[i] <= 1'b1;
                end
            end
            // Clear pending when token sent
            if (out_valid && out_ready) begin
                pending[next_btn] <= 1'b0;
            end
        end
    end

    // Priority encoder - find next pending button
    always @(*) begin
        next_btn = 0;
        for (i = NUM_BUTTONS - 1; i >= 0; i = i - 1) begin
            if (pending[i]) next_btn = i[2:0];
        end
    end

    // Output token generation
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_token <= {`TOKEN_WIDTH{1'b0}};
            out_valid <= 1'b0;
        end else begin
            if (out_valid && out_ready) begin
                // Token accepted
                out_valid <= 1'b0;
            end else if (!out_valid && |pending) begin
                // Generate token for pending button
                out_token <= {`TOKEN_WIDTH{1'b0}};
                out_token[`TOKEN_DEST_HI:`TOKEN_DEST_LO] <= OUTPUT_DEST;
                out_token[`TOKEN_PORT_HI:`TOKEN_PORT_LO] <= OUTPUT_PORT;
                out_token[`TOKEN_TYPE_HI:`TOKEN_TYPE_LO] <= `TTYPE_UINT64;
                out_token[`TOKEN_VALUE_HI:`TOKEN_VALUE_LO] <= {61'd0, next_btn};
                out_valid <= 1'b1;
            end
        end
    end

    assign dbg_pressed = btn_stable;

endmodule
