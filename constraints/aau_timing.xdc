# System clock: 100 MHz
create_clock -name clk -period 10.000 [get_ports clk]

# Asynchronous inputs to first-stage synchronizers
set_false_path -from [get_ports rst] -to [get_pins rst_meta_reg/D]
set_false_path -from [get_ports CS_b] -to [get_pins spi_if_inst/cs_meta_reg/D]
set_false_path -from [get_ports MOSI] -to [get_pins spi_if_inst/mosi_meta_reg/D]
set_false_path -from [get_ports SCLK] -to [get_pins spi_if_inst/sclk_meta_reg/D]
