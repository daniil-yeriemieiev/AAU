# =============================================================================
# Vivado Post-Synthesis Functional Simulation: FSM SEE Fault Injection (EXT_15)
# Verifies REQ_AAU_G_005 (fsm_safe_state = "reset_state" recovery)
#
# Run in Vivado Tcl Console after launching Post-Synthesis Functional Simulation:
#   source scripts/vivado_see_test.tcl
# =============================================================================

# 1. Locate the synthesized FSM state register inside pkt_ctrl
set fsm_objs [get_objects -r /tb_aau/i_dut/pkt_ctrl_inst/*state*]
puts "Detected FSM objects: $fsm_objs"

# Add FSM register to the waveform viewer for documentation screenshots
add_wave $fsm_objs

# 2. Restart simulation and advance past the initial reset sequence
restart
run 500 ns

# 3. Inject illegal FSM states (SEE fault injection) for 1 clock cycle (10 ns).
# Note: Assumes 4-bit one-hot encoding (legal states: 0001, 0010, 0100, 1000),
# where 0000 and 1111 are illegal states. Adjust the index if multiple objects match.
set fsm_reg [lindex $fsm_objs 0]

# Inject illegal all-ones state (4'b1111) and verify automatic recovery to WAIT_FR1
add_force $fsm_reg -radix bin 1111 -cancel_after 10ns
run 100 ns

# Inject illegal all-zeros state (4'b0000) and verify automatic recovery to WAIT_FR1
add_force $fsm_reg -radix bin 0000 -cancel_after 10ns
run 100 ns