# =============================================================================
# Vivado Post-Implementation CDC & MTBF Analysis for Artix-7 (EXT_16)
# Verifies REQ_AAU_G_004 (2-FF synchronizer chains with ASYNC_REG = "TRUE")
#
# Run in Vivado Tcl Console after opening the Implemented Design:
#   source scripts/vivado_mtbf_report.tcl
# =============================================================================

# 1. Verify that ASYNC_REG is preserved on all 4 synchronizer pairs
foreach cell [get_cells -hier -filter {NAME =~ "*_meta*" || NAME =~ "*_sync*"}] {
    set val [get_property ASYNC_REG $cell]
    puts "$cell  ->  ASYNC_REG = $val"
}

# 2. Generate detailed Clock Domain Crossing (CDC) report
report_cdc -details -file cdc_report.rpt


# 3. MTBF limitation for Artix-7
puts "Numerical MTBF reporting is not supported for Artix-7."
puts "Use CDC analysis and synchronizer design review instead."
