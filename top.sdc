create_clock -name clk_osc -period 37.037 -waveform {0 18.518} [get_ports {ext_clk}]

// pll_video (rtl/top.sv): clk_tmds = 27 * 14 / 3 = 126 MHz, the TMDS
// serialisers' fast clock; clk = clk_tmds / 5 = 25.2 MHz through a CLKDIV,
// declared here as / 4 (31.5 MHz) on purpose: the tools place and route
// better against a target above the real one (28 MHz met against 25.5 with
// the real target); what matters is that clk meets 25.2 MHz,
// the dot clock (the VGA's display side). pll_main: clk_mem = 27 * 32 / 9 =
// 96 MHz, the SDRAM controller's; clk_cpu = 96 / 3 = 32 MHz, the machine's;
// and 96 / 8 = 12 MHz for the USB host core.
create_generated_clock -name clk_tmds -source [get_ports {ext_clk}] -master_clock clk_osc -multiply_by 14 -divide_by 3 [get_pins {pll_video_inst/rpll_inst/CLKOUT}]
create_generated_clock -name clk -source [get_pins {pll_video_inst/rpll_inst/CLKOUT}] -master_clock clk_tmds -divide_by 4 [get_pins {clk_div/CLKOUT}]
// (clk_mem declared as 27 * 35 / 9 = 105 MHz for the same reason as clk:
// what matters is that it meets 96)
create_generated_clock -name clk_mem -source [get_ports {ext_clk}] -master_clock clk_osc -multiply_by 35 -divide_by 9 [get_pins {pll_main_inst/rpll_inst/CLKOUT}]
// (clk_cpu: the PLL's CLKOUTD3, clk_mem / 3: 32 MHz, declared as 35. Its
// rising edges are clk_mem's falling ones, as the board shows (a flip-flop
// on clk_cpu sampled on both of clk_mem's edges changes between a falling
// and the next rising edge): the divide by 3 with an even duty cycle comes
// from both of CLKOUT's edges. Declared aligned to the rising ones, the
// crossings were timed against the wrong edges and failed on the board.)
create_generated_clock -name clk_cpu -source [get_pins {pll_main_inst/rpll_inst/CLKOUT}] -master_clock clk_mem -edges {2 5 8} [get_pins {pll_main_inst/rpll_inst/CLKOUTD3}]
create_generated_clock -name clk_usb -source [get_ports {ext_clk}] -master_clock clk_osc -multiply_by 4 -divide_by 9 [get_pins {pll_main_inst/rpll_inst/CLKOUTD}]

// The clocks meet through synchronisers (rtl/top.sv, rtl/pc_sys.sv,
// rtl/mem/sdram_bridge.sv, rtl/video/vga.sv); the serialisers take clk's
// data on their own. clk_mem and clk_cpu (its third) meet synchronously, in
// the bridge's general port: timed.
set_clock_groups -asynchronous -group [get_clocks {clk_osc}] -group [get_clocks {clk_tmds clk}] -group [get_clocks {clk_mem clk_cpu}] -group [get_clocks {clk_usb}]

// The bridge's words (rtl/mem/sdram_bridge.sv): read a clock of the reader's
// or more after they were written, once a register taken from the other
// clock says they are there
set_multicycle_path -setup 2 -end -from [get_clocks {clk_mem}] -to [get_regs {sys/bridge/q_*}]
set_multicycle_path -hold 1 -end -from [get_clocks {clk_mem}] -to [get_regs {sys/bridge/q_*}]
set_multicycle_path -setup 2 -end -from [get_regs {sys/bridge/disp_q* sys/bridge/disp_g*}] -to [get_clocks {clk_cpu}]
set_multicycle_path -hold 1 -end -from [get_regs {sys/bridge/disp_q* sys/bridge/disp_g*}] -to [get_clocks {clk_cpu}]
set_multicycle_path -setup 2 -end -from [get_regs {sys/bridge/m_da* sys/bridge/m_dinfo*}] -to [get_clocks {clk_mem}]
set_multicycle_path -hold 1 -end -from [get_regs {sys/bridge/m_da* sys/bridge/m_dinfo*}] -to [get_clocks {clk_mem}]

// The serialisers' reset: released once, before there is a picture
set_false_path -from [get_regs {rst_px_s0}] -to [get_clocks {clk_tmds}]

report_timing -setup -max_paths 40 -max_common_paths 1
report_timing -setup -max_paths 20 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_mem}]
report_timing -setup -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_mem}]
report_timing -setup -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_cpu}]
report_timing -hold -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_cpu}]
report_timing -hold -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_mem}]
