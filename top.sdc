create_clock -name clk_ref -period 39.683 -waveform {0 19.841} [get_ports {clk_ref}]

// clk_ref: 25.2 MHz from the board's MS5351 (output 1, pin 11; rtl/top.sv).
// pll_video (rtl/top.sv): clk_tmds = 25.2 * 5 = 126 MHz, the TMDS
// serialisers' fast clock; clk = clk_tmds / 5 = 25.2 MHz through a CLKDIV,
// declared here as / 4 (31.5 MHz) on purpose: the tools place and route
// better against a target above the real one (28 MHz met against 25.5 with
// the real target); what matters is that clk meets 25.2 MHz,
// the dot clock (the VGA's output). pll_main: clk_mem = 25.2 * 4 =
// 100.8 MHz, the SDRAM controller's; clk_cpu = clk_mem / 2 = 50.4 MHz, the
// machine's: declared as they are (against 105 and 52.5 MHz the placement
// of the current logic came out worse; which target places best changes
// with the design). They must meet 100.8 and 50.4 (build.sh checks).
// pll_video's 42 MHz / 3.5: 12 MHz for the USB host core.
create_generated_clock -name clk_tmds -source [get_ports {clk_ref}] -master_clock clk_ref -multiply_by 5 [get_pins {pll_video_inst/rpll_inst/CLKOUT}]
create_generated_clock -name clk -source [get_pins {pll_video_inst/rpll_inst/CLKOUT}] -master_clock clk_tmds -divide_by 4 [get_pins {clk_div/CLKOUT}]
create_generated_clock -name clk_mem -source [get_ports {clk_ref}] -master_clock clk_ref -multiply_by 4 [get_pins {pll_main_inst/rpll_inst/CLKOUT}]
// (clk_cpu: the PLL's CLKOUTD, clk_mem / 2 (rtl/top.sv). Not its CLKOUTD3
// nor a CLKDIV: their edges lag CLKOUT's, as the board showed, which the
// timing tools don't know.)
create_generated_clock -name clk_cpu -source [get_pins {pll_main_inst/rpll_inst/CLKOUT}] -master_clock clk_mem -divide_by 2 [get_pins {pll_main_inst/rpll_inst/CLKOUTD}]
create_generated_clock -name clk_usb -source [get_pins {pll_video_inst/rpll_inst/CLKOUT}] -master_clock clk_tmds -multiply_by 2 -divide_by 21 [get_pins {usb_div/CLKOUT}]

// The clocks meet through synchronisers (rtl/top.sv, rtl/pc_sys.sv,
// rtl/mem/sdram_bridge.sv, rtl/video/vga.sv); the serialisers take clk's
// data on their own. clk_mem and clk_cpu (its half) meet synchronously, in
// the bridge's general port: timed.
set_clock_groups -asynchronous -group [get_clocks {clk_ref}] -group [get_clocks {clk_tmds clk}] -group [get_clocks {clk_mem clk_cpu}] -group [get_clocks {clk_usb}]

// The serialisers' reset: released once, before there is a picture
set_false_path -from [get_regs {rst_px_s0}] -to [get_clocks {clk_tmds}]

report_timing -setup -max_paths 40 -max_common_paths 1
report_timing -setup -max_paths 600 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_cpu}]
report_timing -setup -max_paths 20 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_mem}]
report_timing -setup -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_mem}]
report_timing -setup -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_cpu}]
report_timing -hold -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_mem}] -to_clock [get_clocks {clk_cpu}]
report_timing -hold -max_paths 10 -max_common_paths 1 -from_clock [get_clocks {clk_cpu}] -to_clock [get_clocks {clk_mem}]
