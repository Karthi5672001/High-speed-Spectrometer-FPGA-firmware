-------------------------------------------------------------------------------
-- FILE: 05_uart_rx.vhd
--
-- PURPOSE:
--   Receive an asynchronous UART serial stream and convert each valid UART
--   character into one parallel eight-bit byte.
--
-- UART CONFIGURATION:
--   - One start bit
--   - Eight data bits
--   - No parity
--   - One stop bit
--   - Least-significant data bit transmitted first
--
-- ROLE IN THE SPECTROMETER FIRMWARE:
--
--   Commands from the Python host follow this path:
--
--       Python command-line software
--                   |
--                   v
--       Cmod A7 USB-UART bridge
--                   |
--                   v
--                RX_USB
--                   |
--                   v
--               uart_rx
--                   |
--                   | data and valid
--                   v
--           command_decoder
--
--   uart_rx handles only the physical UART byte format. It does not interpret
--   the command header, command ID, or command data.
--
--   command_decoder.vhd receives each completed byte and reconstructs the
--   eight-byte command packet:
--
--       EF 00 CMD_H CMD_L DATA_3 DATA_2 DATA_1 DATA_0
--
-- CURRENT CLOCK AND BAUD SETTINGS:
--
--   Fast clock (spectrometer_top fast_clk):
--
--       60 MHz
--
--   UART baud (host-to-FPGA command link):
--
--       1,000,000 bits per second
--
--   Therefore:
--
--       CLKS_PER_BIT = 60,000,000 / 1,000,000 = 60
--                    = COMMAND_CLKS_PER_BIT in hardware_config
--
--   Each UART bit lasts sixty fast-clock cycles, or one microsecond.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;

entity uart_rx is
    generic (
        CLKS_PER_BIT : positive := 60
    );
    port (
        clock         : in  std_logic;
        reset         : in  std_logic;
        rx            : in  std_logic;
        data          : out std_logic_vector(7 downto 0);
        valid         : out std_logic;
        framing_error : out std_logic
    );
end entity uart_rx;

architecture rtl of uart_rx is
    type state_type is (IDLE, START_BIT, DATA_BITS, STOP_BIT);

    signal state          : state_type := IDLE;
    signal rx_meta        : std_logic := '1';
    signal rx_sync        : std_logic := '1';
    signal clock_count    : natural range 0 to CLKS_PER_BIT - 1 := 0;
    signal bit_index      : natural range 0 to 7 := 0;
    signal shift_register : std_logic_vector(7 downto 0) :=
        (others => '0');

    attribute ASYNC_REG : string;
    attribute ASYNC_REG of rx_meta : signal is "TRUE";
    attribute ASYNC_REG of rx_sync : signal is "TRUE";
begin
    assert CLKS_PER_BIT >= 4
        report "uart_rx requires at least four clocks per UART bit"
        severity failure;

    UART_RECEIVER : process(clock)
    begin
        if rising_edge(clock) then
            -- Two-flop synchronizer for the asynchronous RX input.
            rx_meta <= rx;
            rx_sync <= rx_meta;

            -- valid / framing_error are one-cycle pulses (default low).
            valid         <= '0';
            framing_error <= '0';

            if reset = '1' then
                state          <= IDLE;
                clock_count    <= 0;
                bit_index      <= 0;
                shift_register <= (others => '0');
                data           <= (others => '0');
            else
                case state is
                    -- Idle high; a low level starts start-bit validation,
                    -- waiting half a bit period to sample at its centre.
                    when IDLE =>
                        if rx_sync = '0' then
                            clock_count <= (CLKS_PER_BIT / 2) - 1;
                            state       <= START_BIT;
                        end if;

                    -- Centre of the start bit: still low = genuine start;
                    -- high = glitch, return to idle.
                    when START_BIT =>
                        if clock_count = 0 then
                            if rx_sync = '0' then
                                clock_count <= CLKS_PER_BIT - 1;
                                bit_index   <= 0;
                                state       <= DATA_BITS;
                            else
                                state <= IDLE;
                            end if;
                        else
                            clock_count <= clock_count - 1;
                        end if;

                    -- Sample each data bit at its centre, LSB first.
                    when DATA_BITS =>
                        if clock_count = 0 then
                            shift_register(bit_index) <= rx_sync;
                            clock_count <= CLKS_PER_BIT - 1;

                            if bit_index = 7 then
                                state <= STOP_BIT;
                            else
                                bit_index <= bit_index + 1;
                            end if;
                        else
                            clock_count <= clock_count - 1;
                        end if;

                    -- Stop-bit centre: high = valid byte, low = framing error.
                    when STOP_BIT =>
                        if clock_count = 0 then
                            if rx_sync = '1' then
                                data  <= shift_register;
                                valid <= '1';
                            else
                                framing_error <= '1';
                            end if;

                            state <= IDLE;
                        else
                            clock_count <= clock_count - 1;
                        end if;
                end case;
            end if;
        end if;
    end process UART_RECEIVER;
end architecture rtl;