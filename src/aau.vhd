library IEEE;
use IEEE.STD_LOGIC_1164.ALL;

entity aau is
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;

        -- SPI interface
        SCLK      : in  std_logic;
        CS_b      : in  std_logic;
        MOSI      : in  std_logic;
        MISO      : out std_logic
    );
end entity aau;

architecture rtl of aau is
    constant c_BITS    : integer := 16;
    constant c_CLK_per : time    := 10 ns;

    component spi_if
        generic (
            G_BITS : integer := 16
        );
        port (
            clk       : in  std_logic;
            rst       : in  std_logic;

            -- SPI interface
            SCLK      : in  std_logic;
            CS_b      : in  std_logic;
            MOSI      : in  std_logic;
            MISO      : out std_logic;

            -- Packet Controller interface
            fr_start  : out std_logic;
            fr_end    : out std_logic;
            fr_error  : out std_logic;

            data_out  : out std_logic_vector(G_BITS - 1 downto 0);
            data_in   : in  std_logic_vector(G_BITS - 1 downto 0);
            load_data : in  std_logic
        );
    end component spi_if;

    component pkt_ctrl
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
    end component pkt_ctrl;

    component arith_unit
        generic (
            G_BITS : integer := 16
        );
        port (
            clk      : in  std_logic;
            rst      : in  std_logic;

            -- Packet Controller interface
            data_fr1 : in  std_logic_vector(G_BITS - 1 downto 0);
            we_fr1   : in  std_logic;
            data_fr2 : in  std_logic_vector(G_BITS - 1 downto 0);
            we_fr2   : in  std_logic;

            -- Output interface
            add_res  : out std_logic_vector(G_BITS - 1 downto 0);
            mul_res  : out std_logic_vector(G_BITS - 1 downto 0)
        );
    end component arith_unit;

    -- 2-FF synchronous reset synchronizer (REQ_AAU_G_002, REQ_AAU_G_004)
    signal rst_meta : std_logic := '1';
    signal rst_sync : std_logic := '1';

    -- Instructs Vivado to place both synchronizer FFs in the same slice and prevent SRL inference (MTBF optimization)
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of rst_meta, rst_sync : signal is "TRUE";

    signal sig_fr_start, sig_fr_end, sig_fr_error : std_logic;
    signal sig_data_spi_pkt, sig_data_pkt_spi     : std_logic_vector(c_BITS - 1 downto 0);
    signal sig_load_data                          : std_logic;
    signal sig_add_res, sig_mul_res               : std_logic_vector(c_BITS - 1 downto 0);
    signal sig_fr1, sig_fr2                       : std_logic_vector(c_BITS - 1 downto 0);
    signal sig_we_fr1, sig_we_fr2                 : std_logic;
begin

    -- Synchronize external asynchronous reset into clk domain
    p_rst_sync : process(clk)
    begin
        if rising_edge(clk) then
            rst_meta <= rst;
            rst_sync <= rst_meta;
        end if;
    end process p_rst_sync;

    spi_if_inst : spi_if
        generic map (
            G_BITS => c_BITS
        )
        port map (
            clk       => clk,
            rst       => rst_sync,

            SCLK      => SCLK,
            CS_b      => CS_b,
            MOSI      => MOSI,
            MISO      => MISO,

            fr_start  => sig_fr_start,
            fr_end    => sig_fr_end,
            fr_error  => sig_fr_error,

            data_out  => sig_data_spi_pkt,
            data_in   => sig_data_pkt_spi,
            load_data => sig_load_data
        );

    pkt_ctrl_inst : pkt_ctrl
        generic map (
            G_BITS    => c_BITS,
            G_CLK_per => c_CLK_per
        )
        port map (
            clk       => clk,
            rst       => rst_sync,

            fr_start  => sig_fr_start,
            fr_end    => sig_fr_end,
            fr_error  => sig_fr_error,
            data_in   => sig_data_spi_pkt,
            load_data => sig_load_data,
            data_out  => sig_data_pkt_spi,
            add_res   => sig_add_res,
            mul_res   => sig_mul_res,
            data_fr1  => sig_fr1,
            we_fr1    => sig_we_fr1,
            data_fr2  => sig_fr2,
            we_fr2    => sig_we_fr2
        );

    arith_unit_inst : arith_unit
        generic map (
            G_BITS => c_BITS
        )
        port map (
            clk      => clk,
            rst      => rst_sync,

            data_fr1 => sig_fr1,
            we_fr1   => sig_we_fr1,
            data_fr2 => sig_fr2,
            we_fr2   => sig_we_fr2,
            add_res  => sig_add_res,
            mul_res  => sig_mul_res
        );
end architecture rtl;