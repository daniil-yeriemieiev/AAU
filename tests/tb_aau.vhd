library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;
use IEEE.MATH_REAL.ALL;
use STD.TEXTIO.ALL;

entity tb_aau is
    generic (
        G_SEED1           : positive := 1337;
        G_SEED2           : positive := 4242;
        G_NUM_RAND_PKTS   : natural  := 0;     -- Activated in Step 3
        G_LOG_ALL         : boolean  := false; -- Set true to dump sim_trace.csv
        G_CHECK_SYNC_MISO : boolean  := true;  -- Set false for Post-Impl timing sim
        G_ERR_LOG         : string   := "sim_errors.log";
        G_TRACE_LOG       : string   := "sim_trace.csv"
    );
end entity tb_aau;

architecture Behavioral of tb_aau is
    -- Timing & design parameters
    constant c_CLK_per     : time    := 10 ns;
    constant c_SCLK_1MHz   : time    := 1 us;
    constant c_SCLK_100kHz : time    := 10 us;
    constant c_SCLK_10kHz  : time    := 100 us;
    constant c_TIMEOUT_MAX : time    := 1100 us;
    constant c_DATA_W      : natural := 16;

    constant c_MAX_POS     : integer := 32767;   -- 0x7FFF (+127.99609375)
    constant c_MAX_NEG     : integer := -32768;  -- 0x8000 (-128.0)

    -- SPI interface records
    type t_SPI_MOSI is record
        SCLK : std_logic;
        CS_b : std_logic;
        MOSI : std_logic;
    end record;

    type t_SPI_MISO is record
        MISO : std_logic;
    end record;

    -- Golden Model state & scoreboard counters
    type t_gm_state is (GM_WAIT_FR1, GM_WAIT_FR2);

    type t_golden_model is record
        state         : t_gm_state;
        fr1_buf       : integer;
        exp_sum       : integer;
        exp_mul       : integer;
        t_wait_start  : time;
        frame_id      : natural;
        total_checks  : natural;
        total_errors  : natural;
        consec_errors : natural;
        resync_count  : natural;
    end record;

    type t_int_array is array (natural range <>) of integer;
    constant c_CORNER_VALS : t_int_array(0 to 7) := (
        -32768, -32767, -256, -1, 0, 1, 256, 32767
    );

    -- TB control signals
    signal run_clk_gen      : std_logic := '0';
    signal monitor_en       : std_logic := '0';
    signal sig_miso_err_cnt : natural   := 0;

    -- DUT interface signals
    signal clk, rst : std_logic := '0';
    signal dut_mosi : t_SPI_MOSI := (SCLK => '1', CS_b => '1', MOSI => '0');
    signal dut_miso : t_SPI_MISO;

    ---------------------------------------------------------------------------
    -- Pure helper functions (VHDL-93 compatible)
    ---------------------------------------------------------------------------
    function real_to_q88(val : real) return integer is
    begin
        return integer(round(val * 256.0));
    end function;

    function int_to_hex16(val : integer) return string is
        constant c_HEX : string(1 to 16) := "0123456789ABCDEF";
        variable v_vec : unsigned(15 downto 0);
        variable v_res : string(1 to 6) := "0x0000";
        variable v_nib : integer;
    begin
        v_vec := unsigned(to_signed(val, 16));
        for i in 0 to 3 loop
            v_nib := to_integer(v_vec((3 - i) * 4 + 3 downto (3 - i) * 4));
            v_res(3 + i) := c_HEX(v_nib + 1);
        end loop;
        return v_res;
    end function;

    -- Independent Golden Q8.8 addition with saturation
    function calc_q88_add(a, b : integer) return integer is
        variable v_sum : integer;
    begin
        v_sum := a + b;
        if v_sum > c_MAX_POS then
            return c_MAX_POS;
        elsif v_sum < c_MAX_NEG then
            return c_MAX_NEG;
        else
            return v_sum;
        end if;
    end function;

    -- Independent Golden Q8.8 multiplication with exact floor rounding & saturation
    function calc_q88_mul(a, b : integer) return integer is
        variable v_prod : integer;
        variable v_res  : integer;
    begin
        v_prod := a * b; -- Max abs value is 32768*32768 = 1,073,741,824 (fits in 32-bit integer)
        if v_prod >= 0 then
            v_res := v_prod / 256;
        else
            -- Exact floor division by 256 for negative integers (VHDL '/' truncates toward 0)
            v_res := (v_prod - 255) / 256;
        end if;

        if v_res > c_MAX_POS then
            return c_MAX_POS;
        elsif v_res < c_MAX_NEG then
            return c_MAX_NEG;
        else
            return v_res;
        end if;
    end function;

    ---------------------------------------------------------------------------
    -- Logging helpers
    ---------------------------------------------------------------------------
    procedure write_log_line(file f : text; msg : in string) is
        variable l : line;
    begin
        write(l, msg);
        writeline(f, l);
    end procedure;

    ---------------------------------------------------------------------------
    -- Golden Model & DUT Reset
    ---------------------------------------------------------------------------
    procedure gm_reset(variable gm : inout t_golden_model) is
    begin
        gm.state        := GM_WAIT_FR1;
        gm.fr1_buf      := 0;
        gm.exp_sum      := 0;
        gm.exp_mul      := 0;
        gm.t_wait_start := now;
    end procedure;

    procedure do_reset(
        signal   s_rst      : out   std_logic;
        signal   s_mon_en   : out   std_logic;
        signal   spi_mosi   : out   t_SPI_MOSI;
        variable gm         : inout t_golden_model;
        constant pulse_time : in    time := 10 * c_CLK_per
    ) is
    begin
        s_mon_en      <= '0';
        spi_mosi.cs_b <= '1';
        spi_mosi.sclk <= '1';
        spi_mosi.mosi <= '0';
        s_rst         <= '1';
        wait for pulse_time;
        s_rst         <= '0';
        wait for 10 * c_CLK_per;
        gm_reset(gm);
        s_mon_en      <= '1';
    end procedure;

    ---------------------------------------------------------------------------
    -- Configurable SPI Master BFM
    ---------------------------------------------------------------------------
    procedure send_frame_cfg(
        constant data_in   : in  integer;
        variable data_out  : out integer;
        signal   spi_mosi  : out t_SPI_MOSI;
        signal   spi_miso  : in  t_SPI_MISO;
        constant sclk_per  : in  time     := c_SCLK_1MHz;
        constant num_bits  : in  natural  := c_DATA_W;
        constant duty_pct  : in  positive := 50;
        constant cs_setup  : in  time     := 0 ns; -- 0 ns => default sclk_per/2
        constant cs_hold   : in  time     := 0 ns; -- 0 ns => default sclk_per/2
        constant msb_first : in  boolean  := false
    ) is
        variable v_tx       : std_logic_vector(c_DATA_W - 1 downto 0);
        variable v_rx       : std_logic_vector(c_DATA_W - 1 downto 0) := (others => '0');
        variable v_t_low    : time;
        variable v_t_high   : time;
        variable v_t_setup  : time;
        variable v_t_hold   : time;
        variable v_bit_idx  : natural;
    begin
        v_tx     := std_logic_vector(to_signed(data_in, c_DATA_W));
        v_t_low  := (sclk_per * (100 - duty_pct)) / 100;
        v_t_high := sclk_per - v_t_low;

        if cs_setup = 0 ns then
            v_t_setup := sclk_per / 2;
        else
            v_t_setup := cs_setup;
        end if;

        if cs_hold = 0 ns then
            v_t_hold := sclk_per / 2;
        else
            v_t_hold := cs_hold;
        end if;

        spi_mosi.cs_b <= '0';

        if num_bits = 0 then
            wait for v_t_setup;
        else
            for idx in 0 to num_bits - 1 loop
                if idx = 0 then
                    wait for v_t_setup;
                else
                    wait for v_t_high;
                end if;

                spi_mosi.sclk <= '0';
                if idx < c_DATA_W then
                    if msb_first then
                        v_bit_idx := c_DATA_W - 1 - idx;
                    else
                        v_bit_idx := idx;
                    end if;
                    spi_mosi.mosi <= v_tx(v_bit_idx);
                else
                    spi_mosi.mosi <= '0';
                end if;

                wait for v_t_low;
                spi_mosi.sclk <= '1';

                if idx < c_DATA_W then
                    if msb_first then
                        v_rx(c_DATA_W - 1 - idx) := spi_miso.miso;
                    else
                        v_rx(idx) := spi_miso.miso;
                    end if;
                end if;
            end loop;
            wait for v_t_hold;
        end if;

        spi_mosi.cs_b <= '1';
        data_out := to_integer(signed(v_rx));
    end procedure;

    ---------------------------------------------------------------------------
    -- Scoreboard-wrapped Frame Execution
    ---------------------------------------------------------------------------
    procedure exec_frame(
        constant phase_tag : in    string;
        constant data_in   : in    integer;
        variable data_out  : out   integer;
        variable gm        : inout t_golden_model;
        file     f_err     :       text;
        file     f_trace   :       text;
        signal   spi_mosi  : out   t_SPI_MOSI;
        signal   spi_miso  : in    t_SPI_MISO;
        constant sclk_per  : in    time     := c_SCLK_1MHz;
        constant num_bits  : in    natural  := c_DATA_W;
        constant duty_pct  : in    positive := 50;
        constant cs_setup  : in    time     := 0 ns;
        constant cs_hold   : in    time     := 0 ns;
        constant msb_first : in    boolean  := false
    ) is
        variable v_rx       : integer := 0;
        variable v_exp_miso : integer := 0;
        variable v_gap      : time    := 0 ns;
        variable v_is_fr2   : boolean := false;
        variable v_ok       : boolean := true;
    begin
        gm.frame_id := gm.frame_id + 1;

        -- Mirror pkt_ctrl timeout check before CS_b falls
        if gm.state = GM_WAIT_FR2 then
            v_gap := now - gm.t_wait_start;
            if v_gap >= c_TIMEOUT_MAX then
                gm.state := GM_WAIT_FR1;
            end if;
        end if;

        -- Determine expected MISO output for this frame
        if gm.state = GM_WAIT_FR1 then
            v_exp_miso := gm.exp_sum;
            v_is_fr2   := false;
        else
            v_exp_miso := gm.exp_mul;
            v_is_fr2   := true;
        end if;

        -- Drive physical SPI transaction
        send_frame_cfg(
            data_in   => data_in,
            data_out  => v_rx,
            spi_mosi  => spi_mosi,
            spi_miso  => spi_miso,
            sclk_per  => sclk_per,
            num_bits  => num_bits,
            duty_pct  => duty_pct,
            cs_setup  => cs_setup,
            cs_hold   => cs_hold,
            msb_first => msb_first
        );
        data_out := v_rx;

        -- Check MISO on all valid-length LSb-first frames
        if (num_bits = c_DATA_W) and (not msb_first) then
            gm.total_checks := gm.total_checks + 1;
            if v_rx /= v_exp_miso then
                v_ok             := false;
                gm.total_errors  := gm.total_errors + 1;
                gm.consec_errors := gm.consec_errors + 1;
                write_log_line(f_err,
                    "[ERROR] t=" & time'image(now) &
                    " phase=" & phase_tag &
                    " fr_id=" & integer'image(gm.frame_id) &
                    " slot=" & boolean'image(v_is_fr2) &
                    " sclk=" & time'image(sclk_per) &
                    " gap=" & time'image(v_gap) &
                    " mosi=" & integer'image(data_in) & "(" & int_to_hex16(data_in) & ")" &
                    " exp_miso=" & integer'image(v_exp_miso) & "(" & int_to_hex16(v_exp_miso) & ")" &
                    " got_miso=" & integer'image(v_rx) & "(" & int_to_hex16(v_rx) & ")"
                );
                report "[ERROR] " & phase_tag & " fr_id=" & integer'image(gm.frame_id) &
                       " exp=" & integer'image(v_exp_miso) &
                       " got=" & integer'image(v_rx) severity error;
            else
                gm.consec_errors := 0;
            end if;
        end if;

        -- Optional full trace CSV
        if G_LOG_ALL then
            write_log_line(f_trace,
                integer'image(gm.frame_id) & "," &
                phase_tag & "," &
                time'image(now) & "," &
                time'image(sclk_per) & "," &
                integer'image(num_bits) & "," &
                time'image(v_gap) & "," &
                integer'image(data_in) & "," &
                integer'image(v_exp_miso) & "," &
                integer'image(v_rx) & "," &
                boolean'image(v_ok)
            );
        end if;

        -- Update Golden Model state machine after CS_b rises
        if num_bits = c_DATA_W then
            if gm.state = GM_WAIT_FR1 then
                gm.fr1_buf      := data_in;
                gm.t_wait_start := now;
                gm.state        := GM_WAIT_FR2;
            else
                gm.exp_sum := calc_q88_add(gm.fr1_buf, data_in);
                gm.exp_mul := calc_q88_mul(gm.fr1_buf, data_in);
                gm.state   := GM_WAIT_FR1;
            end if;
        else
            -- Corrupted frame: ignore only this frame; reset timer if in WAIT_FR2
            if gm.state = GM_WAIT_FR2 then
                gm.t_wait_start := now;
            end if;
        end if;
    end procedure;

    ---------------------------------------------------------------------------
    -- Convenience Wrapper for Standard 2-Frame Valid Packet
    ---------------------------------------------------------------------------
    procedure exec_packet(
        constant phase_tag     : in    string;
        constant fr1_in        : in    integer;
        constant fr2_in        : in    integer;
        variable fr1_out       : out   integer;
        variable fr2_out       : out   integer;
        variable gm            : inout t_golden_model;
        file     f_err         :       text;
        file     f_trace       :       text;
        signal   spi_mosi      : out   t_SPI_MOSI;
        signal   spi_miso      : in    t_SPI_MISO;
        constant sclk_per      : in    time := c_SCLK_1MHz;
        constant inter_fr_gap  : in    time := 2 us;
        constant inter_pkt_gap : in    time := 2 us
    ) is
    begin
        exec_frame(phase_tag, fr1_in, fr1_out, gm, f_err, f_trace, spi_mosi, spi_miso, sclk_per);
        wait for inter_fr_gap;
        exec_frame(phase_tag, fr2_in, fr2_out, gm, f_err, f_trace, spi_mosi, spi_miso, sclk_per);
        wait for inter_pkt_gap;
    end procedure;

begin

    ---------------------------------------------------------------------------
    -- DUT Instance
    ---------------------------------------------------------------------------
    i_dut : entity work.aau(rtl)
        port map (
            clk  => clk,
            rst  => rst,
            SCLK => dut_mosi.sclk,
            CS_b => dut_mosi.cs_b,
            MOSI => dut_mosi.mosi,
            MISO => dut_miso.miso
        );

    ---------------------------------------------------------------------------
    -- System Clock Generator (100 MHz)
    ---------------------------------------------------------------------------
    p_clk_bfm : process
    begin
        if run_clk_gen = '1' then
            clk <= '0';
            wait for c_CLK_per / 2;
            clk <= '1';
            wait for c_CLK_per / 2;
        else
            wait until run_clk_gen = '1';
        end if;
    end process p_clk_bfm;

    ---------------------------------------------------------------------------
    -- Passive MISO Glitch & Unknown-State Monitor (REQ_AAU_G_003)
    ---------------------------------------------------------------------------
    p_miso_monitor : process(dut_miso.miso, monitor_en)
        variable v_has_changed : boolean := false;
        variable v_last_change : time    := 0 ns;
    begin
        if monitor_en = '1' then
            -- Check for 'U'/'X'/'Z' both on enable and on every transition
            if (dut_miso.miso /= '0') and (dut_miso.miso /= '1') then
                sig_miso_err_cnt <= sig_miso_err_cnt + 1;
                report "[MISO_MON] Invalid logic state (" & std_logic'image(dut_miso.miso) &
                       ") at " & time'image(now) severity error;
            elsif dut_miso.miso'event then
                if G_CHECK_SYNC_MISO and ((clk /= '1') or (clk'last_event /= 0 ns)) then
                    sig_miso_err_cnt <= sig_miso_err_cnt + 1;
                    report "[MISO_MON] Asynchronous transition on MISO at " &
                           time'image(now) severity error;
                elsif v_has_changed and ((now - v_last_change) < (c_CLK_per / 2)) then
                    sig_miso_err_cnt <= sig_miso_err_cnt + 1;
                    report "[MISO_MON] Glitch (multiple transitions in 1 clk) on MISO at " &
                           time'image(now) severity error;
                end if;
                v_last_change := now;
                v_has_changed := true;
            end if;
        else
            v_has_changed := false;
        end if;
    end process p_miso_monitor;

    ---------------------------------------------------------------------------
    -- Main Verification Sequencer
    ---------------------------------------------------------------------------
    p_stimuli : process
        file f_err   : text open write_mode is G_ERR_LOG;
        file f_trace : text open write_mode is G_TRACE_LOG;

        variable gm : t_golden_model := (
            state         => GM_WAIT_FR1,
            fr1_buf       => 0,
            exp_sum       => 0,
            exp_mul       => 0,
            t_wait_start  => 0 ns,
            frame_id      => 0,
            total_checks  => 0,
            total_errors  => 0,
            consec_errors => 0,
            resync_count  => 0
        );
        variable rx1, rx2  : integer;
        variable v_tot_err : natural;
    begin
        write_log_line(f_err, "=== AAU Verification Log ===");
        write_log_line(f_err, "SEED1=" & integer'image(G_SEED1) & " SEED2=" & integer'image(G_SEED2));
        if G_LOG_ALL then
            write_log_line(f_trace, "frame_id,phase,time,sclk_per,num_bits,gap,mosi,exp_miso,got_miso,ok");
        end if;

        run_clk_gen <= '1';
        do_reset(rst, monitor_en, dut_mosi, gm);

        -----------------------------------------------------------------------
        -- PHASE 1: DIRECTED TESTS (1-to-1 with Verification Matrix CP_AAU_*)
        -----------------------------------------------------------------------
        report "=== PHASE 1: DIRECTED TESTS ===" severity note;

        -- CP_AAU_F_011: Q8.8 fixed-point alignment & quantization input
        exec_packet("CP_AAU_F_011", 384, 576, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_F_011", real_to_q88(2.2), real_to_q88(4.6), rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);

        -- CP_AAU_F_012: Floor rounding (positive 2590.679 -> 2590 & negative -2590.679 -> -2591)
        -- Note: previous packet already queued (563, 1178); reading it back now while sending (-563, 1178)
        exec_packet("CP_AAU_F_012", -563, 1178, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_F_012", 0, 0, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);

        -- CP_AAU_F_013: Positive & negative overflow saturation (0x7FFF / 0x8000)
        exec_packet("CP_AAU_F_013_POS",     25600,  12800, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_F_013_MAX_OK",  32512,    255, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_F_013_MAX_OVF", 32512,    256, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_F_013_NEG_ADD",-25600, -12800, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_F_013_NEG_MUL", 25600, -12800, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_F_013_FLUSH",       0,      0, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);

        -- CP_AAU_I_020: SPI SCLK frequencies (1 MHz, 100 kHz, 10 kHz)
        exec_packet("CP_AAU_I_020_1M",   384,  576, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz,   2 us,   2 us);
        exec_packet("CP_AAU_I_020_100K", 512,  768, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_100kHz, 20 us,  20 us);
        exec_packet("CP_AAU_I_020_10K", -256, 1024, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_10kHz,  200 us, 200 us);
        exec_packet("CP_AAU_I_020_FLUSH",  0,    0, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz,   2 us,   2 us);

        -- CP_AAU_I_021: LSb-first bit ordering (non-symmetric patterns; MSb-first would turn 864 into 1728)
        exec_packet("CP_AAU_I_021", 384, 576, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_I_021",   0,   0, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);

        -- CP_AAU_I_022: Incomplete / oversized frames ignored without breaking packet
        do_reset(rst, monitor_en, dut_mosi, gm);
        -- Invalid frame immediately after reset -> registers must remain 0
        exec_frame("CP_AAU_I_022_COLD_BAD", 12345, rx1, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 15);
        wait for 2 us;
        -- Valid baseline packet (384, 576) -> reads (0, 0), computes (960, 864)
        exec_packet("CP_AAU_I_022_BASE", 384, 576, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        -- Valid 1st frame (1000), followed by 5 invalid frames, then valid 2nd frame (2000)
        exec_frame("CP_AAU_I_022_FR1",    1000, rx1, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 16);
        wait for 2 us;
        exec_frame("CP_AAU_I_022_BAD15",  9999, rx1, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 15);
        wait for 2 us;
        exec_frame("CP_AAU_I_022_BAD17", -5555, rx1, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 17);
        wait for 2 us;
        exec_frame("CP_AAU_I_022_BAD8",   1234, rx1, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 8);
        wait for 2 us;
        exec_frame("CP_AAU_I_022_BAD0",      0, rx1, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 0);
        wait for 2 us;
        exec_frame("CP_AAU_I_022_BAD20",  7777, rx1, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 20);
        wait for 2 us;
        exec_frame("CP_AAU_I_022_FR2",    2000, rx2, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 16);
        wait for 2 us;
        -- Flush to verify result is (1000+2000=3000, floor(1000*2000/256)=7812)
        exec_packet("CP_AAU_I_022_CHECK", 0, 0, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);

        -- CP_AAU_I_023: Link reset timeout (1 ms + 100 us tolerance)
        exec_packet("CP_AAU_I_023_500US",   256,  512, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 500 us,  2 us);
        exec_packet("CP_AAU_I_023_999US",   512,  768, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 999 us,  2 us);
        exec_packet("CP_AAU_I_023_1000US",  768, 1024, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 1000 us, 2 us);

        -- Expired gap (1101 us): Frame A (9000) must be discarded; Frame B (300) becomes new Frame 1
        exec_frame("CP_AAU_I_023_TO_1101_A", 9000, rx1, gm, f_err, f_trace, dut_mosi, dut_miso);
        wait for 1101 us;
        exec_frame("CP_AAU_I_023_TO_1101_B",  300, rx1, gm, f_err, f_trace, dut_mosi, dut_miso);
        wait for 200 us;
        exec_frame("CP_AAU_I_023_TO_1101_C",  400, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        wait for 2 us;

        -- Extended timeout check (2 ms)
        exec_frame("CP_AAU_I_023_TO_2MS_A", 8000, rx1, gm, f_err, f_trace, dut_mosi, dut_miso);
        wait for 2 ms;
        exec_frame("CP_AAU_I_023_TO_2MS_B",  600, rx1, gm, f_err, f_trace, dut_mosi, dut_miso);
        wait for 200 us;
        exec_frame("CP_AAU_I_023_TO_2MS_C",  200, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        wait for 2 us;

        -- CP_AAU_I_024: Packet format order (Sum first, Product second) with distinct sum/product
        exec_packet("CP_AAU_I_024", 512, 768, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);
        exec_packet("CP_AAU_I_024_FLUSH", 0, 0, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);

        -----------------------------------------------------------------------
        -- PHASE 2: CORNER-CASE MATRIX (8 x 8 = 64 critical boundary pairs)
        -----------------------------------------------------------------------
        report "=== PHASE 2: CORNER-CASE MATRIX (64 PAIRS) ===" severity note;
        for i in c_CORNER_VALS'range loop
            for j in c_CORNER_VALS'range loop
                exec_packet(
                    "CORNER",
                    c_CORNER_VALS(i), c_CORNER_VALS(j),
                    rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso
                );
            end loop;
        end loop;
        -- Flush last corner-case result
        exec_packet("CORNER_FLUSH", 0, 0, rx1, rx2, gm, f_err, f_trace, dut_mosi, dut_miso);

        -----------------------------------------------------------------------
        -- Final Summary
        -----------------------------------------------------------------------
        wait for 10 * c_CLK_per;
        monitor_en  <= '0';
        run_clk_gen <= '0';

        v_tot_err := gm.total_errors + sig_miso_err_cnt;

        write_log_line(f_err, "=== SUMMARY ===");
        write_log_line(f_err, "Total frames sent   : " & integer'image(gm.frame_id));
        write_log_line(f_err, "Total MISO checks   : " & integer'image(gm.total_checks));
        write_log_line(f_err, "Data mismatches     : " & integer'image(gm.total_errors));
        write_log_line(f_err, "MISO monitor errors : " & integer'image(sig_miso_err_cnt));
        if v_tot_err = 0 then
            write_log_line(f_err, "STATUS: PASS");
            report "=== SIMULATION PASSED (" & integer'image(gm.total_checks) &
                   " checks, 0 errors) ===" severity note;
        else
            write_log_line(f_err, "STATUS: FAIL");
            report "=== SIMULATION FAILED (" & integer'image(v_tot_err) &
                   " total errors, see " & G_ERR_LOG & ") ===" severity error;
        end if;

        file_close(f_err);
        file_close(f_trace);
        wait;
    end process p_stimuli;

end architecture Behavioral;