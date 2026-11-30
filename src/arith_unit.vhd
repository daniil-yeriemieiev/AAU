library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

entity arith_unit is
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
end entity arith_unit;

architecture rtl of arith_unit is
    constant C_FRAC_BITS : integer := G_BITS / 2;
    constant C_MAX_POS   : signed(G_BITS - 1 downto 0) := to_signed(2**(G_BITS - 1) - 1, G_BITS); -- 0x7FFF (+32767)
    constant C_MAX_NEG   : signed(G_BITS - 1 downto 0) := to_signed(-2**(G_BITS - 1), G_BITS);    -- 0x8000 (-32768)

    signal data_fr1_reg  : signed(G_BITS - 1 downto 0);
    signal data_fr2_reg  : signed(G_BITS - 1 downto 0);
    signal add_result    : signed(G_BITS downto 0);           -- 17-bit signed sum (Q9.8)
    signal mul_result    : signed(2 * G_BITS - 1 downto 0);   -- 32-bit signed product (Q16.16)
begin

    -- Stage 1: Input operand registers
    p_reg : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                data_fr1_reg <= (others => '0');
                data_fr2_reg <= (others => '0');
            else
                if we_fr1 = '1' then
                    data_fr1_reg <= signed(data_fr1);
                end if;
                if we_fr2 = '1' then
                    data_fr2_reg <= signed(data_fr2);
                end if;
            end if;
        end if;
    end process p_reg;

    -- Stage 2: Full-precision arithmetic
    p_compute : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                add_result <= (others => '0');
                mul_result <= (others => '0');
            else
                add_result <= resize(data_fr1_reg, G_BITS + 1) + resize(data_fr2_reg, G_BITS + 1);
                mul_result <= data_fr1_reg * data_fr2_reg;
            end if;
        end if;
    end process p_compute;

    -- Stage 3: Floor rounding (truncation of lower C_FRAC_BITS) & saturation
    p_output : process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                add_res <= (others => '0');
                mul_res <= (others => '0');
            else
                -- Addition saturation
                if add_result > C_MAX_POS then
                    add_res <= std_logic_vector(C_MAX_POS);
                elsif add_result < C_MAX_NEG then
                    add_res <= std_logic_vector(C_MAX_NEG);
                else
                    add_res <= std_logic_vector(add_result(G_BITS - 1 downto 0));
                end if;

                -- Multiplication rounding (floor) and saturation
                if mul_result(2 * G_BITS - 1 downto C_FRAC_BITS) > C_MAX_POS then
                    mul_res <= std_logic_vector(C_MAX_POS);
                elsif mul_result(2 * G_BITS - 1 downto C_FRAC_BITS) < C_MAX_NEG then
                    mul_res <= std_logic_vector(C_MAX_NEG);
                else
                    mul_res <= std_logic_vector(mul_result(G_BITS + C_FRAC_BITS - 1 downto C_FRAC_BITS));
                end if;
            end if;
        end if;
    end process p_output;

end architecture rtl;