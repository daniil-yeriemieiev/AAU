library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;
use IEEE.MATH_REAL.ALL;
use STD.TEXTIO.ALL;

entity tb_aau is
    generic (
        G_SEED1           : positive := 1337;
        G_SEED2           : positive := 4242;
        G_NUM_RAND_PKTS   : natural  := 500;   -- Increase for overnight / CI soak runs
        G_RUN_DIRECTED    : boolean  := true;  -- False skips Phase 1/2/EXT for parallel workers
        G_LOG_ALL         : boolean  := false; -- Set true to dump sim_trace.csv
        G_CHECK_SYNC_MISO : boolean  := true;  -- Set false for Post-Impl timing sim
        G_ERR_LOG         : string   := "sim_errors.log";
        G_TRACE_LOG       : string   := "sim_trace.csv"
    );
end entity tb_aau;

architecture Behavioral of tb_aau is
    -- Timing & design parameters
    constant c_CLK_per        : time    := 10 ns;
    constant c_SCLK_1MHz      : time    := 1 us;
    constant c_SCLK_100kHz    : time    := 10 us;
    constant c_SCLK_10kHz     : time    := 100 us;
    constant c_TIMEOUT_MAX    : time    := 1100 us;
    constant c_DATA_W         : natural := 16;

    constant c_MAX_POS        : integer := 32767;   -- 0x7FFF (+127.99609375)
    constant c_MAX_NEG        : integer := -32768;  -- 0x8000 (-128.0)

    -- Anti-snowball thresholds
    constant c_MAX_CONSEC_ERR : natural := 3;
    constant c_HARD_ERR_CAP   : natural := 1000;
    constant c_RESYNC_PERIOD  : natural := 200;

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
        cur_seed1     : positive;
        cur_seed2     : positive;
    end record;

    -- Functional coverage counters
    type t_cov is record
        cp_f011_q88          : natural;
        cp_f012_floor_pos    : natural;
        cp_f012_floor_neg    : natural;
        cp_f013_add_pos_ovf  : natural;
        cp_f013_add_neg_ovf  : natural;
        cp_f013_mul_pos_ovf  : natural;
        cp_f013_mul_neg_ovf  : natural;
        cp_i020_1m           : natural;
        cp_i020_100k         : natural;
        cp_i020_10k          : natural;
        cp_i021_asym         : natural;
        cp_i022_short        : natural;
        cp_i022_long         : natural;
        cp_i023_valid_gap    : natural;
        cp_i023_timeout      : natural;
        cp_i024_distinct     : natural;
        cp_resets            : natural;
    end record;

    type t_int_array is array (natural range <>) of integer;
    type t_time_array is array (natural range <>) of time;

    constant c_CORNER_VALS : t_int_array(0 to 7) := (
        -32768, -32767, -256, -1, 0, 1, 256, 32767
    );
    constant c_BAD_LENGTHS : t_int_array(0 to 6) := (
        0, 1, 8, 15, 17, 24, 32
    );

    -- TB control signals
    signal run_clk_gen      : std_logic := '0';
    signal monitor_en       : std_logic := '0';
    signal sig_miso_err_cnt : natural   := 0;

    -- DUT interface signals
    signal clk, rst : std_logic  := '0';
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

    function is_bit_symmetric(val : integer) return boolean is
        variable v_vec : std_logic_vector(15 downto 0);
    begin
        v_vec := std_logic_vector(to_signed(val, 16));
        for i in 0 to 7 loop
            if v_vec(i) /= v_vec(15 - i) then
                return false;
            end if;
        end loop;
        return true;
    end function;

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

    function calc_q88_mul(a, b : integer) return integer is
        variable v_prod : integer;
        variable v_res  : integer;
    begin
        v_prod := a * b;
        if v_prod >= 0 then
            v_res := v_prod / 256;
        else
            -- Exact floor division by 256 for negative integers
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
    -- Pseudo-random helpers
    ---------------------------------------------------------------------------
    procedure rand_int(
        variable s1, s2 : inout positive;
        constant lo, hi : in    integer;
        variable res    : out   integer
    ) is
        variable v_r    : real;
        variable v_span : real;
        variable v_val  : integer;
    begin
        uniform(s1, s2, v_r);
        v_span := real(hi - lo) + 1.0;
        v_val  := lo + integer(floor(v_r * v_span));
        if v_val < lo then
            v_val := lo;
        elsif v_val > hi then
            v_val := hi;
        end if;
        res := v_val;
    end procedure;

    procedure rand_operand(
        variable s1, s2 : inout positive;
        variable res    : out   integer
    ) is
        variable v_bucket : integer;
        variable v_idx    : integer;
    begin
        rand_int(s1, s2, 0, 99, v_bucket);
        if v_bucket < 20 then
            -- 20%: critical corner values
            rand_int(s1, s2, c_CORNER_VALS'low, c_CORNER_VALS'high, v_idx);
            res := c_CORNER_VALS(v_idx);
        elsif v_bucket < 30 then
            -- 10%: near positive saturation
            rand_int(s1, s2, 32000, c_MAX_POS, res);
        elsif v_bucket < 40 then
            -- 10%: near negative saturation
            rand_int(s1, s2, c_MAX_NEG, -32000, res);
        elsif v_bucket < 60 then
            -- 20%: small values around zero (tests floor & fractional precision)
            rand_int(s1, s2, -512, 512, res);
        else
            -- 40%: full uniform Q8.8 signed range
            rand_int(s1, s2, c_MAX_NEG, c_MAX_POS, res);
        end if;
    end procedure;

    ---------------------------------------------------------------------------
    -- Logging & Reset helpers
    ---------------------------------------------------------------------------
    procedure write_log_line(file f : text; msg : in string) is
        variable l : line;
    begin
        write(l, msg);
        writeline(f, l);
    end procedure;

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
        variable cov        : inout t_cov;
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
        cov.cp_resets := cov.cp_resets + 1;
        s_mon_en      <= '1';
    end procedure;

    ---------------------------------------------------------------------------
    -- Configurable SPI Master BFM & Multi-Slave Bus Noise Generator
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
        variable v_tx      : std_logic_vector(c_DATA_W - 1 downto 0);
        variable v_rx      : std_logic_vector(c_DATA_W - 1 downto 0) := (others => '0');
        variable v_t_low   : time;
        variable v_t_high  : time;
        variable v_t_setup : time;
        variable v_t_hold  : time;
        variable v_bit_idx : natural;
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

    -- Simulates SPI traffic addressed to another slave while CS_b = '1' (EXT_06)
    procedure send_bus_noise(
        signal   spi_mosi : out t_SPI_MOSI;
        constant num_clks : in  natural := 24;
        constant sclk_per : in  time    := c_SCLK_1MHz
    ) is
    begin
        spi_mosi.cs_b <= '1';
        for idx in 0 to num_clks - 1 loop
            wait for sclk_per / 2;
            spi_mosi.sclk <= '0';
            if (idx mod 2) = 0 then
                spi_mosi.mosi <= '1';
            else
                spi_mosi.mosi <= '0';
            end if;
            wait for sclk_per / 2;
            spi_mosi.sclk <= '1';
        end loop;
        wait for sclk_per / 2;
    end procedure;

    ---------------------------------------------------------------------------
    -- Scoreboard-wrapped Frame Execution + Functional Coverage Update
    ---------------------------------------------------------------------------
    procedure exec_frame(
        constant phase_tag : in    string;
        constant data_in   : in    integer;
        variable data_out  : out   integer;
        variable gm        : inout t_golden_model;
        variable cov       : inout t_cov;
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
        variable v_rx        : integer := 0;
        variable v_exp_miso  : integer := 0;
        variable v_gap       : time    := 0 ns;
        variable v_is_fr2    : boolean := false;
        variable v_ok        : boolean := true;
        variable v_raw_sum   : integer;
        variable v_raw_prod  : integer;
        variable v_floor_mul : integer;
    begin
        gm.frame_id := gm.frame_id + 1;

        -- Mirror pkt_ctrl timeout check before CS_b falls
        if gm.state = GM_WAIT_FR2 then
            v_gap := now - gm.t_wait_start;
            if v_gap >= c_TIMEOUT_MAX then
                gm.state            := GM_WAIT_FR1;
                cov.cp_i023_timeout := cov.cp_i023_timeout + 1;
            else
                cov.cp_i023_valid_gap := cov.cp_i023_valid_gap + 1;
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

        -- SCLK frequency coverage
        if sclk_per = c_SCLK_1MHz then
            cov.cp_i020_1m := cov.cp_i020_1m + 1;
        elsif sclk_per = c_SCLK_100kHz then
            cov.cp_i020_100k := cov.cp_i020_100k + 1;
        elsif sclk_per = c_SCLK_10kHz then
            cov.cp_i020_10k := cov.cp_i020_10k + 1;
        end if;

        -- Check MISO on all valid-length LSb-first frames
        if (num_bits = c_DATA_W) and (not msb_first) then
            gm.total_checks := gm.total_checks + 1;
            if not is_bit_symmetric(v_exp_miso) then
                cov.cp_i021_asym := cov.cp_i021_asym + 1;
            end if;

            if v_rx /= v_exp_miso then
                v_ok             := false;
                gm.total_errors  := gm.total_errors + 1;
                gm.consec_errors := gm.consec_errors + 1;
                write_log_line(f_err,
                    "[ERROR] t=" & time'image(now) &
                    " phase=" & phase_tag &
                    " fr_id=" & integer'image(gm.frame_id) &
                    " seeds=(" & integer'image(gm.cur_seed1) & "," & integer'image(gm.cur_seed2) & ")" &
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

        -- Update Golden Model state machine & arithmetic coverage after CS_b rises
        if num_bits = c_DATA_W then
            if gm.state = GM_WAIT_FR1 then
                gm.fr1_buf      := data_in;
                gm.t_wait_start := now;
                gm.state        := GM_WAIT_FR2;
            else
                v_raw_sum  := gm.fr1_buf + data_in;
                v_raw_prod := gm.fr1_buf * data_in;
                if v_raw_prod >= 0 then
                    v_floor_mul := v_raw_prod / 256;
                else
                    v_floor_mul := (v_raw_prod - 255) / 256;
                end if;

                cov.cp_f011_q88 := cov.cp_f011_q88 + 1;

                if (v_raw_prod mod 256) /= 0 then
                    if v_raw_prod > 0 then
                        cov.cp_f012_floor_pos := cov.cp_f012_floor_pos + 1;
                    else
                        cov.cp_f012_floor_neg := cov.cp_f012_floor_neg + 1;
                    end if;
                end if;

                if v_raw_sum > c_MAX_POS then
                    cov.cp_f013_add_pos_ovf := cov.cp_f013_add_pos_ovf + 1;
                elsif v_raw_sum < c_MAX_NEG then
                    cov.cp_f013_add_neg_ovf := cov.cp_f013_add_neg_ovf + 1;
                end if;

                if v_floor_mul > c_MAX_POS then
                    cov.cp_f013_mul_pos_ovf := cov.cp_f013_mul_pos_ovf + 1;
                elsif v_floor_mul < c_MAX_NEG then
                    cov.cp_f013_mul_neg_ovf := cov.cp_f013_mul_neg_ovf + 1;
                end if;

                gm.exp_sum := calc_q88_add(gm.fr1_buf, data_in);
                gm.exp_mul := calc_q88_mul(gm.fr1_buf, data_in);
                if gm.exp_sum /= gm.exp_mul then
                    cov.cp_i024_distinct := cov.cp_i024_distinct + 1;
                end if;
                gm.state := GM_WAIT_FR1;
            end if;
        else
            if num_bits < c_DATA_W then
                cov.cp_i022_short := cov.cp_i022_short + 1;
            else
                cov.cp_i022_long := cov.cp_i022_long + 1;
            end if;

            -- Corrupted frame: ignore only this frame; reset timer if in WAIT_FR2
            if gm.state = GM_WAIT_FR2 then
                gm.t_wait_start := now;
            end if;
        end if;
    end procedure;

    procedure exec_packet(
        constant phase_tag     : in    string;
        constant fr1_in        : in    integer;
        constant fr2_in        : in    integer;
        variable fr1_out       : out   integer;
        variable fr2_out       : out   integer;
        variable gm            : inout t_golden_model;
        variable cov           : inout t_cov;
        file     f_err         :       text;
        file     f_trace       :       text;
        signal   spi_mosi      : out   t_SPI_MOSI;
        signal   spi_miso      : in    t_SPI_MISO;
        constant sclk_per      : in    time     := c_SCLK_1MHz;
        constant inter_fr_gap  : in    time     := 2 us;
        constant inter_pkt_gap : in    time     := 2 us;
        constant duty_pct      : in    positive := 50;
        constant cs_setup      : in    time     := 0 ns;
        constant cs_hold       : in    time     := 0 ns
    ) is
    begin
        exec_frame(phase_tag, fr1_in, fr1_out, gm, cov, f_err, f_trace, spi_mosi, spi_miso,
                   sclk_per, c_DATA_W, duty_pct, cs_setup, cs_hold, false);
        wait for inter_fr_gap;
        exec_frame(phase_tag, fr2_in, fr2_out, gm, cov, f_err, f_trace, spi_mosi, spi_miso,
                   sclk_per, c_DATA_W, duty_pct, cs_setup, cs_hold, false);
        wait for inter_pkt_gap;
    end procedure;

    -- Mid-frame reset injection while CS_b remains '0' (EXT_07)
    procedure exec_mid_frame_reset(
        signal   s_rst    : out   std_logic;
        signal   spi_mosi : out   t_SPI_MOSI;
        variable gm       : inout t_golden_model;
        variable cov      : inout t_cov;
        constant sclk_per : in    time := c_SCLK_1MHz
    ) is
    begin
        spi_mosi.cs_b <= '0';
        for idx in 0 to 6 loop
            wait for sclk_per / 2;
            spi_mosi.sclk <= '0';
            spi_mosi.mosi <= '1';
            wait for sclk_per / 2;
            spi_mosi.sclk <= '1';
        end loop;

        -- Assert & release reset while CS_b is still low
        s_rst <= '1';
        wait for 5 * c_CLK_per;
        s_rst <= '0';
        wait for 5 * c_CLK_per;
        gm_reset(gm);
        cov.cp_resets := cov.cp_resets + 1;

        -- Clock remaining 9 bits; spi_if.frame_active must keep ignoring them
        for idx in 7 to 15 loop
            wait for sclk_per / 2;
            spi_mosi.sclk <= '0';
            spi_mosi.mosi <= '1';
            wait for sclk_per / 2;
            spi_mosi.sclk <= '1';
        end loop;
        wait for sclk_per / 2;
        spi_mosi.cs_b <= '1';
        wait for 2 us;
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
    -- Passive MISO Glitch & Unknown-State Monitor (REQ_AAU_G_003 / EXT_14)
    ---------------------------------------------------------------------------
    p_miso_monitor : process(dut_miso.miso, monitor_en)
        variable v_has_changed : boolean := false;
        variable v_last_change : time    := 0 ns;
    begin
        if monitor_en = '1' then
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
        file f_trace : text;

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
            resync_count  => 0,
            cur_seed1     => G_SEED1,
            cur_seed2     => G_SEED2
        );

        variable cov : t_cov := (
            cp_f011_q88         => 0,
            cp_f012_floor_pos   => 0,
            cp_f012_floor_neg   => 0,
            cp_f013_add_pos_ovf => 0,
            cp_f013_add_neg_ovf => 0,
            cp_f013_mul_pos_ovf => 0,
            cp_f013_mul_neg_ovf => 0,
            cp_i020_1m          => 0,
            cp_i020_100k        => 0,
            cp_i020_10k         => 0,
            cp_i021_asym        => 0,
            cp_i022_short       => 0,
            cp_i022_long        => 0,
            cp_i023_valid_gap   => 0,
            cp_i023_timeout     => 0,
            cp_i024_distinct    => 0,
            cp_resets           => 0
        );

        variable s1     : positive := G_SEED1;
        variable s2     : positive := G_SEED2;
        variable s1_ext : positive := 777;
        variable s2_ext : positive := 888;

        variable rx1, rx2       : integer;
        variable sum_ab, mul_ab : integer;
        variable sum_ba, mul_ba : integer;
        variable op1, op2       : integer;
        variable v_dice         : integer;
        variable v_bad_idx      : integer;
        variable v_gap_us       : integer;
        variable v_sclk         : time;
        variable v_gap          : time;
        variable v_tot_err      : natural;
        variable v_aborted      : boolean := false;

        constant c_EXT03_GAPS  : t_time_array(0 to 4) := (500 ns, 200 ns, 100 ns, 60 ns, 50 ns);
        constant c_EXT03_PROBE : t_time_array(0 to 4) := (50 ns, 40 ns, 30 ns, 20 ns, 10 ns);
        constant c_EXT12_LENS  : t_int_array(0 to 5)  := (0, 1, 15, 17, 32, 64);
    begin
        write_log_line(f_err, "=== AAU Verification Log ===");
        write_log_line(f_err, "SEED1=" & integer'image(G_SEED1) &
                              " SEED2=" & integer'image(G_SEED2) &
                              " DIRECTED=" & boolean'image(G_RUN_DIRECTED) &
                              " RAND_PKTS=" & integer'image(G_NUM_RAND_PKTS));
        if G_LOG_ALL then
            file_open(f_trace, G_TRACE_LOG, write_mode);
            write_log_line(f_trace, "frame_id,phase,time,sclk_per,num_bits,gap,mosi,exp_miso,got_miso,ok");
        end if;

        run_clk_gen <= '1';
        do_reset(rst, monitor_en, dut_mosi, gm, cov);

        if G_RUN_DIRECTED then
            -------------------------------------------------------------------
            -- PHASE 1: DIRECTED TESTS (1-to-1 with Verification Matrix CP_AAU_*)
            -------------------------------------------------------------------
            report "=== PHASE 1: DIRECTED TESTS ===" severity note;

            -- CP_AAU_F_011 & CP_AAU_F_012
            exec_packet("CP_AAU_F_011", 384, 576, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_F_011", real_to_q88(2.2), real_to_q88(4.6), rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_F_012", -563, 1178, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_F_012", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- CP_AAU_F_013: Positive & negative saturation
            exec_packet("CP_AAU_F_013_POS",     25600,  12800, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_F_013_MAX_OK",  32512,    255, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_F_013_MAX_OVF", 32512,    256, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_F_013_NEG_ADD",-25600, -12800, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_F_013_NEG_MUL", 25600, -12800, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_F_013_FLUSH",       0,      0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- CP_AAU_I_020: SPI SCLK frequencies (1 MHz, 100 kHz, 10 kHz)
            exec_packet("CP_AAU_I_020_1M",   384,  576, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz,   2 us,   2 us);
            exec_packet("CP_AAU_I_020_100K", 512,  768, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_100kHz, 20 us,  20 us);
            exec_packet("CP_AAU_I_020_10K", -256, 1024, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_10kHz,  200 us, 200 us);
            exec_packet("CP_AAU_I_020_FLUSH",  0,    0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz,   2 us,   2 us);

            -- CP_AAU_I_021: LSb-first non-symmetric bit ordering
            exec_packet("CP_AAU_I_021", 384, 576, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_I_021",   0,   0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- CP_AAU_I_022: Incomplete / oversized frames ignored without breaking packet
            do_reset(rst, monitor_en, dut_mosi, gm, cov);
            exec_frame("CP_AAU_I_022_COLD_BAD", 12345, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 15);
            wait for 2 us;
            exec_packet("CP_AAU_I_022_BASE", 384, 576, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_frame("CP_AAU_I_022_FR1",    1000, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 16);
            wait for 2 us;
            exec_frame("CP_AAU_I_022_BAD15",  9999, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 15);
            wait for 2 us;
            exec_frame("CP_AAU_I_022_BAD17", -5555, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 17);
            wait for 2 us;
            exec_frame("CP_AAU_I_022_BAD8",   1234, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 8);
            wait for 2 us;
            exec_frame("CP_AAU_I_022_BAD0",      0, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 0);
            wait for 2 us;
            exec_frame("CP_AAU_I_022_BAD20",  7777, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 20);
            wait for 2 us;
            exec_frame("CP_AAU_I_022_FR2",    2000, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 16);
            wait for 2 us;
            exec_packet("CP_AAU_I_022_CHECK", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- CP_AAU_I_023: Link reset timeout (1 ms + 100 us tolerance)
            exec_packet("CP_AAU_I_023_500US",   256,  512, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 500 us,  2 us);
            exec_packet("CP_AAU_I_023_999US",   512,  768, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 999 us,  2 us);
            exec_packet("CP_AAU_I_023_1000US",  768, 1024, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 1000 us, 2 us);
            exec_frame("CP_AAU_I_023_TO_1101_A", 9000, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 1101 us;
            exec_frame("CP_AAU_I_023_TO_1101_B",  300, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 200 us;
            exec_frame("CP_AAU_I_023_TO_1101_C",  400, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 2 us;

            -- CP_AAU_I_024: Packet format order (Sum first, Product second)
            exec_packet("CP_AAU_I_024", 512, 768, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("CP_AAU_I_024_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -------------------------------------------------------------------
            -- PHASE 2: CORNER-CASE MATRIX (8 x 8 = 64 critical boundary pairs)
            -------------------------------------------------------------------
            report "=== PHASE 2: CORNER-CASE MATRIX (64 PAIRS) ===" severity note;
            for i in c_CORNER_VALS'range loop
                for j in c_CORNER_VALS'range loop
                    exec_packet(
                        "CORNER",
                        c_CORNER_VALS(i), c_CORNER_VALS(j),
                        rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso
                    );
                end loop;
            end loop;
            exec_packet("CORNER_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -------------------------------------------------------------------
            -- EXTENDED TESTS (EXT_01 .. EXT_13; EXT_14 runs passively throughout)
            -------------------------------------------------------------------
            report "=== EXTENDED TESTS (EXT_01 .. EXT_14) ===" severity note;

            -- EXT_01: Timer tolerance sweep around 1.1 ms boundary
            exec_packet("EXT_01_990US",    500, 600, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 990 us,     2 us);
            exec_packet("EXT_01_1000US",   600, 700, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 1000 us,    2 us);
            exec_packet("EXT_01_1099P9US", 700, 800, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 1099900 ns, 2 us);

            exec_frame("EXT_01_1100P1_A", 9000, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 1100100 ns;
            exec_frame("EXT_01_1100P1_B",  300, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 200 us;
            exec_frame("EXT_01_1100P1_C",  400, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 2 us;

            exec_frame("EXT_01_2MS_A", 8000, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 2 ms;
            exec_frame("EXT_01_2MS_B",  600, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 200 us;
            exec_frame("EXT_01_2MS_C",  200, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 2 us;

            exec_frame("EXT_01_3MS_A", 7000, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 3 ms;
            exec_frame("EXT_01_3MS_B",  450, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 200 us;
            exec_frame("EXT_01_3MS_C",  350, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 2 us;
            exec_packet("EXT_01_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_02: Timer behavior on invalid frames
            exec_frame("EXT_02_A_BAD1", 4321, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 15);
            wait for 500 us;
            exec_packet("EXT_02_A_PKT", 1100, 900, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            exec_frame("EXT_02_B_FR1", 1200, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 16);
            wait for 700 us;
            exec_frame("EXT_02_B_BAD", 9999, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 15);
            wait for 700 us;
            exec_frame("EXT_02_B_FR2",  800, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 16);
            wait for 2 us;
            exec_packet("EXT_02_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_03: Minimum inter-packet gap verification (guaranteed safe range)
            for idx in c_EXT03_GAPS'range loop
                exec_packet("EXT_03_SAFE", 300 + idx * 100, 500 + idx * 50,
                            rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso,
                            c_SCLK_1MHz, 2 us, c_EXT03_GAPS(idx));
            end loop;
            exec_packet("EXT_03_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_03 informational hardware-floor characterization (50 ns down to 10 ns)
            write_log_line(f_err, "--- EXT_03 Min Inter-Packet Gap Characterization ---");
            for idx in c_EXT03_PROBE'range loop
                do_reset(rst, monitor_en, dut_mosi, gm, cov);
                send_frame_cfg(384, rx1, dut_mosi, dut_miso, c_SCLK_1MHz);
                wait for 1 us;
                send_frame_cfg(576, rx2, dut_mosi, dut_miso, c_SCLK_1MHz);
                wait for c_EXT03_PROBE(idx);
                send_frame_cfg(0, rx1, dut_mosi, dut_miso, c_SCLK_1MHz);
                wait for 1 us;
                send_frame_cfg(0, rx2, dut_mosi, dut_miso, c_SCLK_1MHz);
                if (rx1 = 960) and (rx2 = 864) then
                    write_log_line(f_err, "[INFO][EXT_03] gap=" & time'image(c_EXT03_PROBE(idx)) & " -> PASS");
                else
                    write_log_line(f_err, "[INFO][EXT_03] gap=" & time'image(c_EXT03_PROBE(idx)) &
                                          " -> LIMIT_HIT (got sum=" & integer'image(rx1) &
                                          ", mul=" & integer'image(rx2) & ", exp=960,864)");
                end if;
            end loop;
            do_reset(rst, monitor_en, dut_mosi, gm, cov);

            -- EXT_04: SPI timing parameters (tight setup/hold, 20/80 & 80/20 duty, non-integer SCLK)
            exec_packet("EXT_04_CS_40NS", 1234, 2345, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso,
                        c_SCLK_1MHz, 2 us, 2 us, 50, 40 ns, 40 ns);
            exec_packet("EXT_04_DUTY_20", -800, 1500, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso,
                        c_SCLK_1MHz, 2 us, 2 us, 20, 0 ns, 0 ns);
            exec_packet("EXT_04_DUTY_80", 1700, -900, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso,
                        c_SCLK_1MHz, 2 us, 2 us, 80, 0 ns, 0 ns);
            for idx in 1 to 10 loop
                exec_packet("EXT_04_997NS",  200 * idx, -150 * idx, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, 997 ns,  2 us, 2 us);
                exec_packet("EXT_04_1003NS", -180 * idx, 250 * idx, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, 1003 ns, 2 us, 2 us);
            end loop;
            exec_packet("EXT_04_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_05: Dynamic SCLK frequency switching mid-packet
            exec_frame("EXT_05_10K_TO_1M_FR1", 1024, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_10kHz);
            wait for 200 us;
            exec_frame("EXT_05_10K_TO_1M_FR2",  512, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz);
            wait for 2 us;

            exec_frame("EXT_05_1M_TO_10K_FR1", -768, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz);
            wait for 20 us;
            exec_frame("EXT_05_1M_TO_10K_FR2",  640, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_10kHz);
            wait for 200 us;

            exec_frame("EXT_05_100K_TO_1M_FR1", 900, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_100kHz);
            wait for 20 us;
            exec_frame("EXT_05_100K_TO_1M_FR2", 450, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz);
            wait for 2 us;
            exec_packet("EXT_05_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_06: Multi-slave bus immunity (SCLK/MOSI noise while CS_b = '1')
            exec_packet("EXT_06_BASE", 384, 576, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            send_bus_noise(dut_mosi, 32, c_SCLK_1MHz);
            exec_frame("EXT_06_FR1", 1000, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 50 us;
            send_bus_noise(dut_mosi, 24, c_SCLK_1MHz);
            wait for 50 us;
            exec_frame("EXT_06_FR2", 2000, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 2 us;
            exec_packet("EXT_06_CHECK", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_07: Mid-frame reset, WAIT_FR2 reset, and async reset deassertion phase sweep
            exec_packet("EXT_07_PRELOAD", 2000, 3000, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_mid_frame_reset(rst, dut_mosi, gm, cov, c_SCLK_1MHz);
            exec_packet("EXT_07_POST_MIDRST", 1000, 2000, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_07_MIDRST_CHK", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            exec_frame("EXT_07_WFR2_FR1", 5000, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait for 100 us;
            do_reset(rst, monitor_en, dut_mosi, gm, cov);
            exec_packet("EXT_07_POST_WFR2", 256, 512, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_07_WFR2_CHK", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            for k in 1 to 9 loop
                wait until rising_edge(clk);
                rst <= '1';
                wait for (5 * c_CLK_per) + (k * 1 ns);
                rst <= '0';
                wait for 10 * c_CLK_per;
                gm_reset(gm);
                cov.cp_resets := cov.cp_resets + 1;
                exec_packet("EXT_07_ASYNC_RST", 256 * k, 512, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
                exec_packet("EXT_07_ASYNC_CHK", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            end loop;

            -- EXT_08: Cold-start & minimum reset pulse width (1 clk and 2 clk)
            exec_packet("EXT_08_PRELOAD", 4000, 5000, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            wait until falling_edge(clk);
            rst <= '1';
            wait for 1 * c_CLK_per;
            rst <= '0';
            wait for 10 * c_CLK_per;
            gm_reset(gm);
            cov.cp_resets := cov.cp_resets + 1;
            exec_packet("EXT_08_1CLK_CHK", 256, 256, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            wait until falling_edge(clk);
            rst <= '1';
            wait for 2 * c_CLK_per;
            rst <= '0';
            wait for 10 * c_CLK_per;
            gm_reset(gm);
            cov.cp_resets := cov.cp_resets + 1;
            exec_frame("EXT_08_COLD_BAD", 1111, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 15);
            wait for 2 us;
            exec_packet("EXT_08_2CLK_CHK", 512, 256, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_08_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_09: Negative floor rounding near zero
            exec_packet("EXT_09_NEG_FLOOR", -1,   1, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_09_NEG_FLOOR",  1,  -1, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_09_NEG_FLOOR", -1, 255, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_09_NEG_FLOOR", -1, 256, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_09_NEG_FLOOR", -1, 257, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_09_FLUSH",      0,   0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_10: Two's complement -128.0 (0x8000) traps
            exec_packet("EXT_10_M128_SQ",    -32768, -32768, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_10_M128_M1",    -32768,   -256, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_10_M128_P1",    -32768,    256, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_10_M128_OVF",   -32768,    257, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_10_M128_INBND", -32768,    255, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_10_FLUSH",           0,      0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_11: Algebraic invariants (commutativity, identities, opposite-sign boundary)
            exec_packet("EXT_11_COMM_AB", -563, 1178, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_11_COMM_BA", 1178, -563, sum_ab, mul_ab, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_11_COMM_RD",    0,    0, sum_ba, mul_ba, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            if (sum_ab /= sum_ba) or (mul_ab /= mul_ba) then
                gm.total_errors := gm.total_errors + 1;
                write_log_line(f_err, "[ERROR] EXT_11 commutativity failed");
                report "[ERROR] EXT_11 commutativity failed" severity error;
            end if;
            exec_packet("EXT_11_ID_ZERO",  12345,      0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_11_ID_ONE",  -12345,    256, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_11_OPP_BND",  32767, -32768, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_packet("EXT_11_FLUSH",        0,      0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_12: Bit counter saturation (0, 1, 15, 17, 32, 64 bits)
            exec_packet("EXT_12_BASE", 400, 600, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            exec_frame("EXT_12_FR1", 1500, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 16);
            wait for 2 us;
            for idx in c_EXT12_LENS'range loop
                exec_frame("EXT_12_BAD", 2222 + idx, rx1, gm, cov, f_err, f_trace, dut_mosi, dut_miso,
                           c_SCLK_1MHz, c_EXT12_LENS(idx));
                wait for 2 us;
            end loop;
            exec_frame("EXT_12_FR2", 500, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso, c_SCLK_1MHz, 16);
            wait for 2 us;
            exec_packet("EXT_12_CHECK", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);

            -- EXT_13: Back-to-back pipeline stress (60 packets at 100 ns gaps; isolated seeds)
            for idx in 1 to 60 loop
                rand_operand(s1_ext, s2_ext, op1);
                rand_operand(s1_ext, s2_ext, op2);
                exec_packet("EXT_13_STRESS", op1, op2, rx1, rx2, gm, cov, f_err, f_trace,
                            dut_mosi, dut_miso, c_SCLK_1MHz, 100 ns, 100 ns);
            end loop;
            exec_packet("EXT_13_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
        end if;

        -----------------------------------------------------------------------
        -- PHASE 3: CONSTRAINED-RANDOM FUZZING + ANTI-SNOWBALL
        -----------------------------------------------------------------------
        if G_NUM_RAND_PKTS > 0 then
            report "=== PHASE 3: CONSTRAINED-RANDOM FUZZING (" &
                   integer'image(G_NUM_RAND_PKTS) & " packets) ===" severity note;

            for pkt in 1 to G_NUM_RAND_PKTS loop
                gm.cur_seed1 := s1;
                gm.cur_seed2 := s2;

                -- Periodic scheduled reset (normal or mid-frame)
                if (pkt mod c_RESYNC_PERIOD) = 0 then
                    if ((pkt / c_RESYNC_PERIOD) mod 2) = 0 then
                        do_reset(rst, monitor_en, dut_mosi, gm, cov);
                    else
                        exec_mid_frame_reset(rst, dut_mosi, gm, cov, c_SCLK_1MHz);
                    end if;
                end if;

                -- Select SCLK frequency: 93% 1 MHz, 6% 100 kHz, 1% 10 kHz
                rand_int(s1, s2, 0, 99, v_dice);
                if v_dice < 93 then
                    v_sclk := c_SCLK_1MHz;
                elsif v_dice < 99 then
                    v_sclk := c_SCLK_100kHz;
                else
                    v_sclk := c_SCLK_10kHz;
                end if;

                -- 10% chance: multi-slave bus noise while CS_b = '1'
                rand_int(s1, s2, 0, 99, v_dice);
                if v_dice < 10 then
                    send_bus_noise(dut_mosi, 16, c_SCLK_1MHz);
                end if;

                -- 10% chance: corrupted frame before Frame 1
                rand_int(s1, s2, 0, 99, v_dice);
                if v_dice < 10 then
                    rand_int(s1, s2, c_BAD_LENGTHS'low, c_BAD_LENGTHS'high, v_bad_idx);
                    rand_operand(s1, s2, op1);
                    exec_frame("RAND_BAD_PRE", op1, rx1, gm, cov, f_err, f_trace,
                               dut_mosi, dut_miso, c_SCLK_1MHz, c_BAD_LENGTHS(v_bad_idx));
                    wait for 2 us;
                end if;

                -- Frame 1
                rand_operand(s1, s2, op1);
                exec_frame("RAND_FR1", op1, rx1, gm, cov, f_err, f_trace,
                           dut_mosi, dut_miso, v_sclk);

                -- 15% chance: corrupted frame between Frame 1 and Frame 2
                rand_int(s1, s2, 0, 99, v_dice);
                if v_dice < 15 then
                    wait for 20 us;
                    rand_int(s1, s2, c_BAD_LENGTHS'low, c_BAD_LENGTHS'high, v_bad_idx);
                    rand_operand(s1, s2, op2);
                    exec_frame("RAND_BAD_MID", op2, rx2, gm, cov, f_err, f_trace,
                               dut_mosi, dut_miso, c_SCLK_1MHz, c_BAD_LENGTHS(v_bad_idx));
                end if;

                -- Select inter-frame gap (avoiding 1099.95..1100.05 us CDC deadband)
                rand_int(s1, s2, 0, 99, v_dice);
                if v_dice < 2 then
                    -- 2% chance: deliberate timeout (1150..1400 us)
                    rand_int(s1, s2, 1150, 1400, v_gap_us);
                    v_gap := v_gap_us * 1 us;
                    wait for v_gap;
                    rand_operand(s1, s2, op1);
                    rand_operand(s1, s2, op2);
                    exec_packet("RAND_POST_TO", op1, op2, rx1, rx2, gm, cov, f_err, f_trace,
                                dut_mosi, dut_miso, v_sclk, 5 us, 2 us);
                else
                    -- Valid gap: 1..20 us (fast, 94%) or 100..950 us (wide, 4%)
                    if v_dice < 96 then
                        rand_int(s1, s2, 1, 20, v_gap_us);
                    else
                        rand_int(s1, s2, 100, 950, v_gap_us);
                    end if;
                    wait for v_gap_us * 1 us;

                    -- Frame 2
                    rand_operand(s1, s2, op2);
                    exec_frame("RAND_FR2", op2, rx2, gm, cov, f_err, f_trace,
                               dut_mosi, dut_miso, v_sclk);
                    wait for 2 us;
                end if;

                -- Anti-snowball check: auto-resync after 3 consecutive mismatches
                if gm.consec_errors >= c_MAX_CONSEC_ERR then
                    gm.resync_count  := gm.resync_count + 1;
                    gm.consec_errors := 0;
                    write_log_line(f_err,
                        "[RESYNC] t=" & time'image(now) &
                        " pkt=" & integer'image(pkt) &
                        " -> " & integer'image(c_MAX_CONSEC_ERR) &
                        " consecutive errors detected; resetting DUT & Golden Model");
                    report "[RESYNC] Auto-reset triggered at random pkt " &
                           integer'image(pkt) severity warning;
                    do_reset(rst, monitor_en, dut_mosi, gm, cov);
                end if;

                -- Hard error cap for unattended soak runs
                if (gm.total_errors + sig_miso_err_cnt) >= c_HARD_ERR_CAP then
                    v_aborted := true;
                    write_log_line(f_err, "[ABORT] Hard error cap (" &
                                          integer'image(c_HARD_ERR_CAP) & ") reached at pkt " &
                                          integer'image(pkt));
                    report "[ABORT] Hard error cap reached" severity error;
                    exit;
                end if;
            end loop;

            -- Final flush to verify last random packet
            if not v_aborted then
                exec_packet("RAND_FLUSH", 0, 0, rx1, rx2, gm, cov, f_err, f_trace, dut_mosi, dut_miso);
            end if;
        end if;

        -----------------------------------------------------------------------
        -- Final Summary & Functional Coverage Report
        -----------------------------------------------------------------------
        wait for 10 * c_CLK_per;
        monitor_en  <= '0';
        run_clk_gen <= '0';

        v_tot_err := gm.total_errors + sig_miso_err_cnt;

        write_log_line(f_err, "=== FUNCTIONAL COVERAGE ===");
        write_log_line(f_err, "CP_AAU_F_011 (Q8.8 valid pkts)       : " & integer'image(cov.cp_f011_q88));
        write_log_line(f_err, "CP_AAU_F_012 (floor pos trunc)       : " & integer'image(cov.cp_f012_floor_pos));
        write_log_line(f_err, "CP_AAU_F_012 (floor neg trunc)       : " & integer'image(cov.cp_f012_floor_neg));
        write_log_line(f_err, "CP_AAU_F_013 (add +sat / -sat)       : " & integer'image(cov.cp_f013_add_pos_ovf) &
                                                                   " / " & integer'image(cov.cp_f013_add_neg_ovf));
        write_log_line(f_err, "CP_AAU_F_013 (mul +sat / -sat)       : " & integer'image(cov.cp_f013_mul_pos_ovf) &
                                                                   " / " & integer'image(cov.cp_f013_mul_neg_ovf));
        write_log_line(f_err, "CP_AAU_I_020 (1M / 100k / 10k)       : " & integer'image(cov.cp_i020_1m) &
                                                                   " / " & integer'image(cov.cp_i020_100k) &
                                                                   " / " & integer'image(cov.cp_i020_10k));
        write_log_line(f_err, "CP_AAU_I_021 (asymmetric MISO)       : " & integer'image(cov.cp_i021_asym));
        write_log_line(f_err, "CP_AAU_I_022 (short / long frames)   : " & integer'image(cov.cp_i022_short) &
                                                                   " / " & integer'image(cov.cp_i022_long));
        write_log_line(f_err, "CP_AAU_I_023 (valid gap / timeout)   : " & integer'image(cov.cp_i023_valid_gap) &
                                                                   " / " & integer'image(cov.cp_i023_timeout));
        write_log_line(f_err, "CP_AAU_I_024 (sum /= mul pkts)       : " & integer'image(cov.cp_i024_distinct));
        write_log_line(f_err, "EXT_07/08    (total resets tested)   : " & integer'image(cov.cp_resets));

        write_log_line(f_err, "=== SUMMARY ===");
        write_log_line(f_err, "Total frames sent    : " & integer'image(gm.frame_id));
        write_log_line(f_err, "Total MISO checks    : " & integer'image(gm.total_checks));
        write_log_line(f_err, "Data mismatches      : " & integer'image(gm.total_errors));
        write_log_line(f_err, "MISO monitor errors  : " & integer'image(sig_miso_err_cnt));
        write_log_line(f_err, "Auto-resync events   : " & integer'image(gm.resync_count));
        if v_tot_err = 0 then
            write_log_line(f_err, "STATUS: PASS");
            report "=== SIMULATION PASSED (" & integer'image(gm.total_checks) &
                   " checks, 0 errors, resyncs=" & integer'image(gm.resync_count) &
                   ") ===" severity note;
        else
            write_log_line(f_err, "STATUS: FAIL");
            report "=== SIMULATION FAILED (" & integer'image(v_tot_err) &
                   " total errors, see " & G_ERR_LOG & ") ===" severity error;
        end if;

        file_close(f_err);
        if G_LOG_ALL then
            file_close(f_trace);
        end if;
        wait;
    end process p_stimuli;

end architecture Behavioral;