# fft_xsdb_bringup.tcl - Zybo Z7-20 one-click JTAG bring-up for FFT demo
# Invoked by run_xsdb_bringup.bat with FFT_ROOT pointing to repo root (parent of submission/)

# Resolve submission root directly from this script's parent directory (works inside repo OR extracted 7z anywhere)
set script_dir [file dirname [file normalize [info script]]]
set sub_dir    [file normalize [file join $script_dir ".."]]
set bit_file   [file join $sub_dir "4_Boot_Artifacts" "axi_fft_zynq.bit"]
set elf_file   [file join $sub_dir "4_Boot_Artifacts" "fft_hw_test.elf"]
set ps7_glob   [glob -nocomplain [file join $sub_dir "2_Vivado_Project" "axi_fft_zynq.gen" "sources_1" "bd" "design_1" "ip" "*ps7*" "ps7_init.tcl"]]

if {[llength $ps7_glob] == 0} {
    puts "ERROR: ps7_init.tcl not found under $sub_dir/2_Vivado_Project/"
    exit 1
}
set ps7_file [lindex $ps7_glob 0]

puts "BIT : $bit_file"
puts "PS7 : $ps7_file"
puts "ELF : $elf_file"

connect
targets -set -filter {name =~ "APU*"}
rst -system
after 500

puts "Programming FPGA bitstream..."
fpga -file $bit_file
after 500

targets -set -filter {name =~ "ARM*#0"}
rst -processor
after 200

puts "Running ps7_init & ps7_post_config..."
source $ps7_file
ps7_init
ps7_post_config
after 200

puts "Downloading & starting fft_hw_test.elf..."
dow $elf_file
con
after 500
puts "Bring-up complete. Connect UART 115200 8N1 and Vivado Hardware Manager (Open Target only)."
exit
