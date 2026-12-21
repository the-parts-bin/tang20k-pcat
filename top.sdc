create_clock -name clk_osc -period 37.037 -waveform {0 18.518} [get_ports {ext_clk}]

// pll_video (rtl/top.sv): clk_tmds = 27 * 14 / 3 = 126 MHz, the TMDS
// serialisers' fast clock; clk = clk_tmds / 5 = 25.2 MHz through a CLKDIV,
// declared here as / 4 (31.5 MHz) on purpose: the tools place and route
// better against a target above the real one (28 MHz met against 25.5 with
// the real target); what matters is that clk meets 25.2 MHz,
// the dot clock (the VGA's output). pll_main: clk_mem = 27 * 13 / 4 =
// 87.75 MHz, the SDRAM controller's; clk_cpu = clk_mem / 2 = 43.875 MHz,
// the machine's. pll_video's 42 MHz / 3.5: 12 MHz for the USB host core.
create_generated_clock -name clk_tmds -source [get_ports {ext_clk}] -master_clock clk_osc -multiply_by 14 -divide_by 3 [get_pins {pll_video_inst/rpll_inst/CLKOUT}]
create_generated_clock -name clk -source [get_pins {pll_video_inst/rpll_inst/CLKOUT}] -master_clock clk_tmds -divide_by 4 [get_pins {clk_div/CLKOUT}]
// (clk_mem declared as 27 * 32 / 9 = 96 MHz for the same reason as clk:
// what matters is that it meets 87.75)
create_generated_clock -name clk_mem -source [get_ports {ext_clk}] -master_clock clk_osc -multiply_by 32 -divide_by 9 [get_pins {pll_main_inst/rpll_inst/CLKOUT}]
// (clk_cpu: clk_mem through a CLKDIV / 2 (rtl/top.sv), 43.875 MHz,
// declared as 48. Not the PLL's CLKOUTD3: its divide by 3 rises on
// CLKOUT's falling edges, as the board showed, which the timing tools don't
// know.)
create_generated_clock -name clk_cpu -source [get_pins {pll_main_inst/rpll_inst/CLKOUT}] -master_clock clk_mem -divide_by 2 [get_pins {pll_main_inst/rpll_inst/CLKOUTD}]
create_generated_clock -name clk_usb -source [get_pins {pll_video_inst/rpll_inst/CLKOUT}] -master_clock clk_tmds -multiply_by 2 -divide_by 21 [get_pins {usb_div/CLKOUT}]

// The clocks meet through synchronisers (rtl/top.sv, rtl/pc_sys.sv,
// rtl/mem/sdram_bridge.sv, rtl/video/vga.sv); the serialisers take clk's
// data on their own. clk_mem and clk_cpu (its half) meet synchronously, in
// the bridge's general port: timed.
set_clock_groups -asynchronous -group [get_clocks {clk_osc}] -group [get_clocks {clk_tmds clk}] -group [get_clocks {clk_mem clk_cpu}] -group [get_clocks {clk_usb}]

// The serialisers' reset: released once, before there is a picture
set_false_path -from [get_regs {rst_px_s0}] -to [get_clocks {clk_tmds}]

report_timing -setup -max_paths 40 -max_common_paths 1
report_timing -setup -max_paths 600 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_cpu}]
report_timing -setup -max_paths 20 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_mem}]
report_timing -setup -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_mem}]
report_timing -setup -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_cpu}]
report_timing -hold -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_cpu}]
report_timing -hold -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_mem}]
