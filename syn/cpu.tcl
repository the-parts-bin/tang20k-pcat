# The cpu386 core alone (syn/cpu_top.sv): run from the repository's root by
# syn/build.sh.
set_device GW2AR-LV18QN88C8/I7 -name GW2AR-18C
add_file rtl/cpu386/cpu386.sv
add_file rtl/cpu386/optab_rom.sv
add_file syn/cpu_top.sv
add_file syn/cpu.cst
add_file syn/cpu.sdc
set_option -top_module cpu_top
set_option -output_base_name cpu
set_option -verilog_std sysv2017
set_option -include_path "build/ucode"
set_option -place_option 2
set_option -route_option 2
run all
