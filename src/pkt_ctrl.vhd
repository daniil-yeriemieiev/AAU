library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

entity pkt_ctrl is
    generic (
        G_BITS    : integer := 16;
        G_CLK_per : time    := 10 ns
    );
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;

        -- Interface to spi_if
        fr_start  : in  std_logic;
        fr_end    : in  std_logic;
        fr_error  : in  std_logic;
        data_in   : in  std_logic_vector(G_BITS - 1 downto 0);
        load_data : out std_logic;
        data_out  : out std_logic_vector(G_BITS - 1 downto 0);

        -- Interface to arith_unit
        add_res   : in  std_logic_vector(G_BITS - 1 downto 0);
        mul_res   : in  std_logic_vector(G_BITS - 1 downto 0);
        data_fr1  : out std_logic_vector(G_BITS - 1 downto 0);
        we_fr1    : out std_logic;
        data_fr2  : out std_logic_vector(G_BITS - 1 downto 0);
        we_fr2    : out std_logic
    );
end entity pkt_ctrl;

architecture rtl of pkt_ctrl is
    -- 1.1 ms = 1 ms spec + 100 us tolerance (REQ_AAU_I_023)
    constant C_MAX_TICK : integer := 1100 us / G_CLK_per;

    type t_state is (WAIT_FR1, RX_FR1, WAIT_FR2, RX_FR2);
    signal state : t_state := WAIT_FR1;

    -- Forces Vivado to preserve safe recovery logic (REQ_AAU_G_005)
    attribute fsm_safe_state : string;
    attribute fsm_safe_state of state : signal is "reset_state";

    signal timeout_cnt : integer range 0 to C_MAX_TICK := 0;
begin

    p_fsm : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                state       <= WAIT_FR1;
                timeout_cnt <= 0;
                data_fr1    <= (others => '0');
                data_fr2    <= (others => '0');
                we_fr1      <= '0';
                we_fr2      <= '0';
                load_data   <= '0';
                data_out    <= (others => '0');
            else
                -- Default 1-clock strobe values
                we_fr1    <= '0';
                we_fr2    <= '0';
                load_data <= '0';

                case state is
                    when WAIT_FR1 =>
                        timeout_cnt <= 0;
                        if fr_start = '1' then
                            data_out  <= add_res;
                            load_data <= '1';
                            state     <= RX_FR1;
                        end if;

                    when RX_FR1 =>
                        if fr_end = '1' then
                            if fr_error = '0' then
                                data_fr1    <= data_in;
                                timeout_cnt <= 0;
                                state       <= WAIT_FR2;
                            else
                                -- Corrupted 1st frame: ignore and stay waiting for 1st frame
                                state <= WAIT_FR1;
                            end if;
                        end if;

                    when WAIT_FR2 =>
                        if fr_start = '1' then
                            data_out    <= mul_res;
                            load_data   <= '1';
                            timeout_cnt <= 0;
                            state       <= RX_FR2;
                        elsif timeout_cnt >= C_MAX_TICK - 1 then
                            -- Link reset timeout (REQ_AAU_I_023): discard 1st frame
                            timeout_cnt <= 0;
                            state       <= WAIT_FR1;
                        else
                            timeout_cnt <= timeout_cnt + 1;
                        end if;

                    when RX_FR2 =>
                        if fr_end = '1' then
                            if fr_error = '0' then
                                data_fr2 <= data_in;
                                we_fr1   <= '1';
                                we_fr2   <= '1';
                                state    <= WAIT_FR1;
                            else
                                -- Corrupted 2nd frame: ignore only this frame, keep 1st frame
                                timeout_cnt <= 0;
                                state       <= WAIT_FR2;
                            end if;
                        end if;

                    when others =>
                        timeout_cnt <= 0;
                        state       <= WAIT_FR1;
                end case;
            end if;
        end if;
    end process p_fsm;

end architecture rtl;