# FSM SEE Fault Injection (EXT_15)
# REQ_AAU_G_005
# Vivado Post-Synthesis Functional Simulation
# Hamming-2 encoding:
# WAIT_FR1 = 000
# RX_FR1   = 011
# WAIT_FR2 = 101
# RX_FR2   = 110

proc aau_see_test {} {

    restart
    run 500 ns

    # Locate synthesized FSM state signals
    set q1_list {}
    set q02_list {}

    foreach s [get_objects /tb_aau/i_dut/pkt_ctrl_inst/*] {

        if {[string first {FSM_hamming2_state_reg_n_0_[1]} $s] >= 0} {
            lappend q1_list $s
        }

        if {[string first {^out} $s] >= 0} {
            lappend q02_list $s
        }
    }

    if {[llength $q1_list] != 1 || [llength $q02_list] != 1} {
        error "FAIL: Expected FSM signals not found uniquely"
    }

    set q1 [lindex $q1_list 0]
    set q02 [lindex $q02_list 0]

    # Verify initial state RX_FR1 = 011
    set b1 [get_value -radix bin $q1]
    set b02 [get_value -radix bin $q02]

    puts "INITIAL: Q1=$b1 Q2,Q0=$b02"

    if {$b1 ne "1" || $b02 ne "01"} {
        error "FAIL: Expected RX_FR1 (011)"
    }

    # Inject a single-bit fault: 011 -> 001
    add_force -radix bin -cancel_after 12ns $q1 0
    run 1 ns

    set b1 [get_value -radix bin $q1]
    set b02 [get_value -radix bin $q02]

    puts "FAULT: Q1=$b1 Q2,Q0=$b02"

    if {$b1 ne "0" || $b02 ne "01"} {
        error "FAIL: Fault injection unsuccessful"
    }

    # Verify automatic recovery: 001 -> 000
    run 19 ns

    set b1 [get_value -radix bin $q1]
    set b02 [get_value -radix bin $q02]

    puts "RECOVERY: Q1=$b1 Q2,Q0=$b02"

    if {$b1 ne "0" || $b02 ne "00"} {
        error "FAIL: FSM did not recover to WAIT_FR1"
    }

    puts "PASS: EXT_15 - Hamming-2 SEE recovery"
}

aau_see_test
