-------------------------------------------------------------------------------
-- FILE: 08a_command_cdc.vhd
--
-- PURPOSE:
--   Transfer complete decoded commands from the 60 MHz UART/decoder domain
--   into the 10 MHz command-controller domain.
--
-- HANDSHAKE:
--   The source captures one command and toggles request_toggle.
--   The destination detects the toggle, copies the stable command data and
--   returns an acknowledge toggle.
--
--   The source does not accept another command until the previous command has
--   been acknowledged.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;

use work.protocol_types.all;


entity command_cdc is
    port (
        -----------------------------------------------------------------------
        -- 60 MHz source domain
        -----------------------------------------------------------------------

        source_clock :
            in std_logic;

        source_reset :
            in std_logic;

        source_command :
            in command_type;

        source_ready :
            out std_logic;


        -----------------------------------------------------------------------
        -- 10 MHz destination domain
        -----------------------------------------------------------------------

        destination_clock :
            in std_logic;

        destination_reset :
            in std_logic;

        destination_command :
            out command_type
    );
end entity command_cdc;


architecture rtl of command_cdc is

    ---------------------------------------------------------------------------
    -- Stable command mailbox in the source domain
    ---------------------------------------------------------------------------

    signal command_id_hold :
        std_logic_vector(15 downto 0) := (others => '0');

    signal command_data_hold :
        std_logic_vector(31 downto 0) := (others => '0');


    ---------------------------------------------------------------------------
    -- Source-to-destination request toggle
    ---------------------------------------------------------------------------

    signal request_toggle_source :
        std_logic := '0';

    signal request_meta_destination :
        std_logic := '0';

    signal request_sync_destination :
        std_logic := '0';

    signal request_previous_destination :
        std_logic := '0';


    ---------------------------------------------------------------------------
    -- Destination-to-source acknowledgement toggle
    ---------------------------------------------------------------------------

    signal acknowledge_toggle_destination :
        std_logic := '0';

    signal acknowledge_meta_source :
        std_logic := '0';

    signal acknowledge_sync_source :
        std_logic := '0';


    ---------------------------------------------------------------------------
    -- Synchronizer attributes
    ---------------------------------------------------------------------------

    attribute ASYNC_REG : string;

    attribute ASYNC_REG of request_meta_destination :
        signal is "TRUE";

    attribute ASYNC_REG of request_sync_destination :
        signal is "TRUE";

    attribute ASYNC_REG of acknowledge_meta_source :
        signal is "TRUE";

    attribute ASYNC_REG of acknowledge_sync_source :
        signal is "TRUE";

begin

    ---------------------------------------------------------------------------
    -- The source may accept another command only after acknowledgement.
    ---------------------------------------------------------------------------

    source_ready <=
        '1'
        when request_toggle_source = acknowledge_sync_source
        else '0';


    ---------------------------------------------------------------------------
    -- 60 MHz source process
    ---------------------------------------------------------------------------

    SOURCE_PROCESS : process(source_clock)
    begin
        if rising_edge(source_clock) then

            acknowledge_meta_source <=
                acknowledge_toggle_destination;

            acknowledge_sync_source <=
                acknowledge_meta_source;

            if source_reset = '1' then

                command_id_hold <=
                    (others => '0');

                command_data_hold <=
                    (others => '0');

                request_toggle_source <=
                    '0';

                acknowledge_meta_source <=
                    '0';

                acknowledge_sync_source <=
                    '0';

            elsif
                source_command.valid = '1' and
                request_toggle_source = acknowledge_sync_source
            then

                command_id_hold <=
                    source_command.command_id;

                command_data_hold <=
                    source_command.data;

                request_toggle_source <=
                    not request_toggle_source;

            end if;

        end if;
    end process SOURCE_PROCESS;


    ---------------------------------------------------------------------------
    -- 10 MHz destination process
    ---------------------------------------------------------------------------

    DESTINATION_PROCESS : process(destination_clock)
    begin
        if rising_edge(destination_clock) then

            destination_command.valid <= '0';

            request_meta_destination <=
                request_toggle_source;

            request_sync_destination <=
                request_meta_destination;

            request_previous_destination <=
                request_sync_destination;

            if destination_reset = '1' then

                destination_command <=
                    COMMAND_IDLE;

                request_meta_destination <=
                    '0';

                request_sync_destination <=
                    '0';

                request_previous_destination <=
                    '0';

                acknowledge_toggle_destination <=
                    '0';

            elsif
                request_sync_destination /=
                request_previous_destination
            then

                destination_command.command_id <=
                    command_id_hold;

                destination_command.data <=
                    command_data_hold;

                destination_command.valid <=
                    '1';

                acknowledge_toggle_destination <=
                    request_sync_destination;

            end if;

        end if;
    end process DESTINATION_PROCESS;

end architecture rtl;
