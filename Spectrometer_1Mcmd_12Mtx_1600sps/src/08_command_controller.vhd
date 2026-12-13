-------------------------------------------------------------------------------
-- FILE: 08_command_controller.vhd
--
-- PURPOSE:
--   Interpret complete commands received from command_decoder.vhd and update
--   the spectrometer's operating configuration.
--
-- ROLE IN THE SPECTROMETER FIRMWARE:
--
--   The host-command path is:
--
--       Python host software
--               |
--               v
--       USB-UART bridge
--               |
--               v
--            uart_rx
--               |
--               v
--       command_decoder
--               |
--               | command_in
--               v
--       command_controller
--               |
--               +--> run_enable
--               +--> single_request
--               +--> integration_counts
--               +--> test_mode
--               +--> accepted_count
--               +--> command_pulse
--
--   command_decoder.vhd identifies the command ID and data field.
--   command_controller.vhd applies the command to the stored configuration.
--
-- COMMANDS:
--
--   0x1000: Set integration time only (does NOT start acquisition)
--
--       command_in.data contains integration time in microseconds.
--
--       The requested value is:
--         1. Clamped to MIN_INTEGRATION_US and MAX_INTEGRATION_US.
--         2. Converted into 5 MHz detector-clock counts.
--         3. Stored in integration_counts.
--         4. run_enable is cleared; acquisition is NOT started. Use
--            0x4000 with data bit 0 = '1' to start continuous acquisition.
--
--       Example:
--
--           data = 200 us
--           COUNTS_PER_US = 5
--           integration_counts = 1,000
--
--
--   0x4000: Control continuous acquisition
--
--       command_in.data(0) = '0':
--           Disable continuous acquisition.
--
--       command_in.data(0) = '1':
--           Enable or resume continuous acquisition using the stored
--           integration time.
--
--
--   0x4001: Request one spectrum
--
--       Produces a one-system-clock pulse on single_request.
--
--       spectrometer_top.vhd latches this pulse in single_pending until the
--       scheduler can safely start the acquisition.
--
--
--   0x5000: Select input/test-data mode
--
--       command_in.data(1 downto 0) = "00":
--           Use real 12-bit ADC data.
--
--       command_in.data(1 downto 0) = "01":
--           Use deterministic pixel-ramp test data.
--
--       command_in.data(1 downto 0) = "10":
--           Use frame-varying ramp test data.
--
--       command_in.data(1 downto 0) = "11":
--           Reserved.
--
--
-- UNSUPPORTED COMMANDS:
--
--   Unsupported command IDs are ignored. They do not change the configuration,
--   increment accepted_count, or assert command_pulse.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

use work.hardware_config.all;
use work.protocol_types.all;

entity command_controller is
    port (
        clock              : in  std_logic;
        reset              : in  std_logic;
        command_in         : in  command_type;
        run_enable         : out std_logic;
        single_request     : out std_logic;
        integration_counts : out unsigned(31 downto 0);
        test_mode          : out std_logic_vector(1 downto 0);
        accepted_count     : out unsigned(31 downto 0);
        command_pulse      : out std_logic
    );
end entity command_controller;

architecture rtl of command_controller is
    signal accepted_count_reg : unsigned(31 downto 0) :=
        (others => '0');
begin
    accepted_count <= accepted_count_reg;

    COMMAND_CONTROL_PROCESS : process(clock)
        variable requested_us : natural;
    begin
        if rising_edge(clock) then
            single_request <= '0';
            command_pulse  <= '0';

            if reset = '1' then
                run_enable <= '0';

                integration_counts <=
                    us_to_counts(DEFAULT_INTEGRATION_US);

                test_mode          <= "00";
                accepted_count_reg <= (others => '0');

            elsif command_in.valid = '1' then
                case command_in.command_id is
                    -- Configure integration without starting acquisition.
                    when x"1000" =>
                        requested_us :=
                            clamp_us(unsigned(command_in.data));

                        integration_counts <=
                            us_to_counts(requested_us);

                        run_enable         <= '0';
                        accepted_count_reg <= accepted_count_reg + 1;
                        command_pulse      <= '1';

                    -- Stop or start continuous acquisition.
                    when x"4000" =>
                        run_enable         <= command_in.data(0);
                        accepted_count_reg <= accepted_count_reg + 1;
                        command_pulse      <= '1';

                    -- Request exactly one spectrum.
                    when x"4001" =>
                        single_request     <= '1';
                        accepted_count_reg <= accepted_count_reg + 1;
                        command_pulse      <= '1';

                    -- Select real ADC or test-pattern mode.
                    when x"5000" =>
                        test_mode <= command_in.data(1 downto 0);
                        accepted_count_reg <= accepted_count_reg + 1;
                        command_pulse      <= '1';

                    when others =>
                        null;
                end case;
            end if;
        end if;
    end process COMMAND_CONTROL_PROCESS;
end architecture rtl;
