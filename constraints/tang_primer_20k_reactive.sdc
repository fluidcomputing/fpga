// Strict Single-Cycle SDC for Tang Primer 20K Reactive FLUID Fabric (27 MHz)
// ZERO multicycle relaxations, ZERO false paths on synchronous logic!

create_clock -name clk -period 37.037 -waveform {0 18.518} [get_ports {clk}]

set_false_path -from [get_ports {uart_rx}]
set_false_path -to   [get_ports {uart_tx led[*]}]
