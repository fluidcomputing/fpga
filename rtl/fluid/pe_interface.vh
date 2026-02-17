// FLUID PE Interface Definitions
// Standard interface for all Processing Elements
//
// Mirrors emulator's ProcessingElement trait:
//   - pe_id: unique identifier
//   - can_accept(port): check if port ready
//   - accept_token(token): receive token
//   - tick(): execute, emit outputs
//   - is_busy(): execution status

`ifndef PE_INTERFACE_VH
`define PE_INTERFACE_VH

`include "token_defs.vh"

// ============================================================================
// PE Input Interface Macros
// ============================================================================

// Standard PE input port (directly from router)
// active-high valid/ready handshake
`define PE_INPUT_PORTS \
    input  wire [`TOKEN_WIDTH-1:0] in_token, \
    input  wire                    in_valid, \
    output wire                    in_ready

// ============================================================================
// PE Output Interface Macros
// ============================================================================

// Standard PE output port (to router)
`define PE_OUTPUT_PORTS \
    output wire [`TOKEN_WIDTH-1:0] out_token, \
    output wire                    out_valid, \
    input  wire                    out_ready

// ============================================================================
// PE Debug Interface
// ============================================================================

// Standard debug outputs for all PEs
`define PE_DEBUG_PORTS \
    output wire                    dbg_busy, \
    output wire                    dbg_fired

// ============================================================================
// Port Collector Constants
// ============================================================================

// Maximum ports per PE (can override per-PE)
`define PE_MAX_PORTS 8

// Port state
`define PORT_EMPTY  1'b0
`define PORT_VALID  1'b1

// ============================================================================
// PE Class IDs (matches emulator)
// ============================================================================

// Upper nibble identifies PE class
`define PE_CLASS_MASK       16'hF000

`define PE_CLASS_ALU        16'h1000  // Arithmetic/Logic Unit
`define PE_CLASS_BRANCH     16'h2000  // Conditional branching
`define PE_CLASS_MEMORY     16'h3000  // Memory load/store
`define PE_CLASS_REGISTER   16'h4000  // Register file
`define PE_CLASS_DISPATCHER 16'h5000  // Request dispatcher
`define PE_CLASS_FORK       16'h6000  // Token duplicator
`define PE_CLASS_FSM        16'h7000  // Finite state machine
`define PE_CLASS_LOOP       16'h8000  // Loop controller
`define PE_CLASS_TIMER      16'h9000  // Timer/delay
`define PE_CLASS_SCHEDULER  16'hA000  // Multi-graph scheduler
`define PE_CLASS_CAPMINT    16'hB000  // Capability mint
`define PE_CLASS_UART       16'hC000  // UART I/O
`define PE_CLASS_SINK       16'hF000  // Output collector

// Special PE IDs
`define PE_ID_SINK          16'hFFFF  // Default sink
`define PE_ID_BROADCAST     16'hFFFE  // Broadcast to all

// ============================================================================
// Firing Policies
// ============================================================================

// How PE decides when to execute
`define FIRE_ALL_PORTS      2'd0  // Wait for all ports (ALU, Branch)
`define FIRE_ANY_PORT       2'd1  // Fire on any input (Sink)
`define FIRE_SPECIFIC       2'd2  // Custom pattern (FSM, Loop)

`endif // PE_INTERFACE_VH
