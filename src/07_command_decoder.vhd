-------------------------------------------------------------------------------
-- FILE: 07_command_decoder.vhd
--
-- PURPOSE:
--   Reconstruct one complete command from the individual UART bytes produced
--   by uart_rx.vhd.
--
-- COMMAND-PACKET FORMAT:
--
--   Every command contains eight bytes:
--
--       Byte 0: 0xEF
--       Byte 1: 0x00
--       Byte 2: command ID bits 15 downto 8
--       Byte 3: command ID bits 7 downto 0
--       Byte 4: command data bits 31 downto 24
--       Byte 5: command data bits 23 downto 16
--       Byte 6: command data bits 15 downto 8
--       Byte 7: command data bits 7 downto 0
--
--   Example command:
--
--       EF 00 10 00 00 00 00 C8
--
--   Decodes as:
--
--       command_id = 0x1000
--       data       = 0x000000C8 = 200
--
--   In the current firmware, command 0x1000 interprets the data value as an
--   integration time in microseconds.
--
-- ROLE IN THE SPECTROMETER FIRMWARE:
--
--   The command path is:
--
--       Python host
--           |
--           v
--       USB-UART bridge
--           |
--           v
--       uart_rx
--           |
--           | byte_in and byte_valid
--           v
--       command_decoder
--           |
--           | command_out
--           v
--       command_cdc (60 MHz -> 10 MHz mailbox)
--           |
--           v
--       command_controller (10 MHz sys_clk)
--
--   uart_rx handles UART bit timing and outputs individual bytes.
--
--   command_decoder:
--
--       - finds the EF 00 packet header;
--       - collects the remaining six bytes;
--       - separates the command ID from the command data;
--       - pulses command_out.valid for one clock cycle.
--
--   command_controller.vhd then interprets the decoded command.
--
-- TIMEOUT:
--
--   If a command begins but the remaining bytes do not arrive within
--   TIMEOUT_CYCLES, the partial packet is discarded.
--
--   With the top-level generic TIMEOUT_CYCLES = FAST_CLOCK_HZ / 100
--   = 600,000 cycles on the 60 MHz fast clock:
--
--       600,000 cycles / 60,000,000 cycles/s = 0.01 s = 10 ms
--
--   A complete eight-byte command at 1 Mbaud requires approximately 80 us,
--   so the 10 ms timeout provides substantial margin while still allowing
--   recovery from incomplete packets.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use work.protocol_types.all;

entity command_decoder is
    generic (
        TIMEOUT_CYCLES : positive := 600000
    );
    port (
        clock       : in  std_logic;
        reset       : in  std_logic;
        byte_in     : in  std_logic_vector(7 downto 0);
        byte_valid  : in  std_logic;
        command_out : out command_type
    );
end entity command_decoder;

architecture rtl of command_decoder is
    signal byte_index    : natural range 0 to 7 := 0;
    signal timeout_count : natural range 0 to TIMEOUT_CYCLES := 0;
    signal payload       : std_logic_vector(47 downto 0) :=
        (others => '0');
begin
    COMMAND_DECODER_PROCESS : process(clock)
        variable next_payload : std_logic_vector(47 downto 0);
    begin
        if rising_edge(clock) then
            command_out.valid <= '0';

            if reset = '1' then
                byte_index    <= 0;
                timeout_count <= 0;
                payload       <= (others => '0');
                command_out   <= COMMAND_IDLE;

            elsif byte_valid = '1' then
                timeout_count <= 0;

                -- Byte-position state machine for the 8-byte packet
                -- EF 00 CMD_H CMD_L DATA(3..0). Any mismatched header
                -- byte quietly restarts the search (no error output:
                -- command validity is decided by complete packets).
                case byte_index is
                    when 0 =>
                        if byte_in = x"EF" then
                            byte_index <= 1;
                        end if;

                    when 1 =>
                        if byte_in = x"00" then
                            byte_index <= 2;
                            payload    <= (others => '0');
                        elsif byte_in = x"EF" then
                            byte_index <= 1;
                        else
                            byte_index <= 0;
                        end if;

                    when others =>
                        -- Shift the new byte into the 48-bit payload
                        -- register (command ID + 32-bit data).
                        next_payload :=
                            payload(39 downto 0) & byte_in;

                        payload <= next_payload;

                        if byte_index = 7 then
                            command_out.command_id <=
                                next_payload(47 downto 32);

                            command_out.data <=
                                next_payload(31 downto 0);

                            command_out.valid <= '1';
                            byte_index        <= 0;
                        else
                            byte_index <= byte_index + 1;
                        end if;
                end case;

            elsif byte_index /= 0 then
                -- Partial packet: discard it if the inter-byte timeout
                -- expires (host stalled or bytes were lost).
                if timeout_count = TIMEOUT_CYCLES - 1 then
                    byte_index    <= 0;
                    timeout_count <= 0;
                    payload       <= (others => '0');
                else
                    timeout_count <= timeout_count + 1;
                end if;
            else
                timeout_count <= 0;
            end if;
        end if;
    end process COMMAND_DECODER_PROCESS;
end architecture rtl;
