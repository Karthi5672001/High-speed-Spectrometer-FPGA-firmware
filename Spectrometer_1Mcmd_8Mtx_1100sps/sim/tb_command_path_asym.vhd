-------------------------------------------------------------------------------
-- FILE: tb_command_path_asym.vhd
--
-- PURPOSE:
--   End-to-end command-path regression: uart_rx -> command_decoder ->
--   command_cdc -> command_controller, at the rate the host actually uses
--   for commands.
--
-- REVISION NOTE (asymmetric 1 Mbaud command / 8 Mbaud spectrum version):
--   * Commands are received at 1 Mbaud. The spectrum TX direction runs at
--     8 Mbaud (covered by tb_uart_loopback and tb_python_cosim); the command RX
--     direction runs at 1 Mbaud. This testbench therefore drives command
--     bytes with 1 us bit periods (1 Mbaud) and instantiates uart_rx with
--     CLKS_PER_BIT = 60 on the 60 MHz fast clock, exactly as
--     spectrometer_top does (COMMAND_CLKS_PER_BIT = 60).
--   * Command 0x1000 configures integration only and must NOT start
--     acquisition. Continuous acquisition is started explicitly with
--     0x4000 data bit 0 = '1'. The previous version of this testbench drove
--     100 ns bits and asserted that 0x1000 raised run_enable; both
--     expectations were wrong and are corrected here.
--
-- CLOCK DOMAINS:
--   fast_clk = 60 MHz (16.667 ns)  -- uart_rx, command_decoder
--   sys_clk  = 10 MHz (100 ns)     -- command_controller (post-CDC)
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

use work.hardware_config.all;
use work.protocol_types.all;


entity tb_command_path_asym is
end entity tb_command_path_asym;


architecture sim of tb_command_path_asym is

    constant FAST_CLK_PERIOD :
        time := 16667 ps;

    constant SYS_CLK_PERIOD :
        time := 100 ns;

    ---------------------------------------------------------------------------
    -- Command UART bit period: 1 Mbaud -> 1 us per bit.
    -- 60 MHz / 60 clocks-per-bit = 1 Mbaud.
    ---------------------------------------------------------------------------
    constant COMMAND_BIT_PERIOD :
        time := 1 us;


    signal fast_clk :
        std_logic := '0';

    signal sys_clk :
        std_logic := '0';

    signal fast_reset :
        std_logic := '1';

    signal sys_reset :
        std_logic := '1';

    signal serial_rx :
        std_logic := '1';


    signal rx_byte :
        std_logic_vector(7 downto 0);

    signal rx_valid :
        std_logic;

    signal rx_error :
        std_logic;


    signal command_fast :
        command_type := COMMAND_IDLE;

    signal command_sys :
        command_type := COMMAND_IDLE;

    signal command_cdc_ready :
        std_logic;


    signal run_enable :
        std_logic;

    signal single_request :
        std_logic;
        
    signal single_seen :
        std_logic := '0';

    signal integration_counts :
        unsigned(31 downto 0);

    signal test_mode :
        std_logic_vector(1 downto 0);

    signal accepted_count :
        unsigned(31 downto 0);

    signal command_pulse :
        std_logic;

begin

    -- Configuration checks for this firmware version (statement part).
    assert COMMAND_BAUD = 1000000
        report "COMMAND_BAUD must be 1,000,000 in this testbench" severity failure;
    assert COMMAND_CLKS_PER_BIT = 60
        report "COMMAND_CLKS_PER_BIT must be 60 in this testbench" severity failure;
    assert SPECTRUM_BAUD = 8000000
        report "SPECTRUM_BAUD must be 8,000,000 in this firmware version" severity failure;
    assert FAST_CLKS_PER_BIT = 7
        report "FAST_CLKS_PER_BIT must be 7 (minimum clocks/bit, fractional) in this firmware version" severity failure;

    fast_clk <=
        not fast_clk after FAST_CLK_PERIOD / 2;

    sys_clk <=
        not sys_clk after SYS_CLK_PERIOD / 2;


    ---------------------------------------------------------------------------
    -- Command receiver: 60 clocks per bit on the 60 MHz fast clock = 1 Mbaud.
    ---------------------------------------------------------------------------
    U_RX : entity work.uart_rx
        generic map (
            CLKS_PER_BIT => COMMAND_CLKS_PER_BIT
        )
        port map (
            clock         => fast_clk,
            reset         => fast_reset,
            rx            => serial_rx,
            data          => rx_byte,
            valid         => rx_valid,
            framing_error => rx_error
        );


    U_DECODER : entity work.command_decoder
        generic map (
            TIMEOUT_CYCLES => 600000
        )
        port map (
            clock       => fast_clk,
            reset       => fast_reset,
            byte_in     => rx_byte,
            byte_valid  => rx_valid,
            command_out => command_fast
        );


    U_CDC : entity work.command_cdc
        port map (
            source_clock        => fast_clk,
            source_reset        => fast_reset,
            source_command      => command_fast,
            source_ready        => command_cdc_ready,

            destination_clock   => sys_clk,
            destination_reset   => sys_reset,
            destination_command => command_sys
        );


    U_CONTROLLER : entity work.command_controller
        port map (
            clock              => sys_clk,
            reset              => sys_reset,
            command_in         => command_sys,
            run_enable         => run_enable,
            single_request     => single_request,
            integration_counts => integration_counts,
            test_mode          => test_mode,
            accepted_count     => accepted_count,
            command_pulse      => command_pulse
        );
        
    SINGLE_MONITOR : process(sys_clk)
        begin
            if rising_edge(sys_clk) then
                if sys_reset = '1' then
                    single_seen <= '0';
                elsif single_request = '1' then
                    single_seen <= '1';
                end if;
            end if;
        end process SINGLE_MONITOR;

    STIMULUS : process

        -- Send one 8-N-1 byte at COMMAND_BIT_PERIOD (1 Mbaud), LSB first.
        procedure send_uart_byte (
            constant byte_value :
                in std_logic_vector(7 downto 0)
        ) is
        begin

            -- Start bit.
            serial_rx <= '0';
            wait for COMMAND_BIT_PERIOD;

            -- Eight data bits, least-significant bit first.
            for bit_index in 0 to 7 loop
                serial_rx <= byte_value(bit_index);
                wait for COMMAND_BIT_PERIOD;
            end loop;

            -- Stop bit.
            serial_rx <= '1';
            wait for COMMAND_BIT_PERIOD;

        end procedure send_uart_byte;


        -- Send a complete 8-byte EF 00 ... command packet.
        procedure send_command_packet (
            constant command_id :
                in std_logic_vector(15 downto 0);

            constant command_data :
                in std_logic_vector(31 downto 0)
        ) is
        begin

            send_uart_byte(x"EF");
            send_uart_byte(x"00");

            send_uart_byte(command_id(15 downto 8));
            send_uart_byte(command_id(7 downto 0));

            send_uart_byte(command_data(31 downto 24));
            send_uart_byte(command_data(23 downto 16));
            send_uart_byte(command_data(15 downto 8));
            send_uart_byte(command_data(7 downto 0));

        end procedure send_command_packet;

    begin

        serial_rx <= '1';

        wait for 500 ns;

        wait until falling_edge(fast_clk);
        fast_reset <= '0';

        wait until falling_edge(sys_clk);
        sys_reset <= '0';

        wait for 500 ns;


        -----------------------------------------------------------------------
        -- 1. Set 200 us integration. This must NOT start acquisition.
        --    A command packet is 8 bytes * 10 bits * 1 us = 80 us at 1 Mbaud.
        -----------------------------------------------------------------------

        send_command_packet(
            x"1000",
            x"000000C8"
        );

        wait for 5 us;

        assert integration_counts = to_unsigned(1000, 32)
            report "Integration count was not set to 1000"
            severity failure;

        assert run_enable = '0'
            report "0x1000 must configure integration without starting acquisition"
            severity failure;

        assert accepted_count = to_unsigned(1, 32)
            report "First command was not counted"
            severity failure;


        -----------------------------------------------------------------------
        -- 2. Select ramp test mode.
        -----------------------------------------------------------------------

        send_command_packet(
            x"5000",
            x"00000001"
        );

        wait for 5 us;

        assert test_mode = "01"
            report "Ramp test mode was not selected"
            severity failure;

        assert accepted_count = to_unsigned(2, 32)
            report "Second command was not counted"
            severity failure;


        -----------------------------------------------------------------------
        -- 3. Explicitly start continuous acquisition.
        -----------------------------------------------------------------------

        send_command_packet(
            x"4000",
            x"00000001"
        );

        wait for 5 us;

        assert run_enable = '1'
            report "0x4000 data=1 did not start continuous acquisition"
            severity failure;

        assert accepted_count = to_unsigned(3, 32)
            report "Start command was not counted"
            severity failure;


        -----------------------------------------------------------------------
        -- 4. Stop continuous acquisition.
        -----------------------------------------------------------------------

        send_command_packet(
            x"4000",
            x"00000000"
        );

        wait for 5 us;

        assert run_enable = '0'
            report "Stop command did not clear run_enable"
            severity failure;

        assert accepted_count = to_unsigned(4, 32)
            report "Stop command was not counted"
            severity failure;


        -----------------------------------------------------------------------
        -- 5. Request exactly one frame.
        --
        -- Command 0x4001 causes command_controller to pulse single_request
        -- for one 10 MHz system-clock cycle. SINGLE_MONITOR records that
        -- pulse in single_seen so that the testbench cannot miss it.
        -----------------------------------------------------------------------

        assert single_seen = '0'
            report "single_seen was unexpectedly high before command 0x4001"
            severity failure;

        send_command_packet(
            x"4001",
            x"00000000"
        );

        wait for 5 us;

        assert single_seen = '1'
            report "Single-frame request pulse was not observed"
            severity failure;

        assert accepted_count = to_unsigned(5, 32)
            report "Single-frame command was not counted"
            severity failure;

        assert run_enable = '0'
            report "Single-frame command unexpectedly enabled continuous acquisition"
            severity failure;

        assert rx_error = '0'
            report "UART framing error occurred"
            severity failure;

        report
            "tb_command_path_asym PASSED at 1 Mbaud command rate"
            severity note;

        wait;

    end process STIMULUS;

end architecture sim;
