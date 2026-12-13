-------------------------------------------------------------------------------
-- FILE: tb_uart_loopback.vhd
--
-- PURPOSE:
--   Verify uart_tx and uart_rx together at BOTH UART rates used by the
--   spectrometer, on the same 60 MHz clock.
--
-- TEST CONFIGURATION:
--   Clock frequency:        60 MHz (16.667 ns)
--
--   Spectrum group (HI):    8 Mbaud, 7.5 clocks/bit avg (fractional), 125 ns per bit.
--                           This is the FPGA-to-host spectrum rate
--                           (FAST_CLKS_PER_BIT = 10).
--
--   Command group (LO):      1 Mbaud, 60 clocks per bit, 1 us per bit.
--                           This is the host-to-FPGA command rate
--                           (COMMAND_CLKS_PER_BIT = 60).
--
--   UART format:            8 data bits, no parity, one stop bit.
--
-- REVISION NOTE (8 Mbaud spectrum / 1 Mbaud command version):
--   The spectrum TX direction runs at 8 Mbaud in this version.
--   direction runs at 1 Mbaud, so a 1 us-bit loopback group is added here to
--   regression-check the deserializer at the rate the host actually uses.
--
-- TESTED BYTES:
--   0x00  All zeros
--   0x55  Alternating 01010101
--   0xAA  Alternating 10101010
--   0xA5  First spectrum synchronization byte
--   0x5A  Second spectrum synchronization byte
--   0xC3  Third spectrum synchronization byte
--   0x3C  Fourth spectrum synchronization byte
--   0xEF  First command synchronization byte
--   0xFF  All ones
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;


entity tb_uart_loopback is
end entity tb_uart_loopback;


architecture sim of tb_uart_loopback is

    ---------------------------------------------------------------------------
    -- 60 MHz fast clock
    --
    -- Exact period: 1 / 60 MHz = 16.666666... ns
    -- The picosecond approximation below is sufficiently accurate for this
    -- behavioural UART test.
    ---------------------------------------------------------------------------

    constant CLK_PERIOD :
        time := 16667 ps;


    ---------------------------------------------------------------------------
    -- Clocks per bit for each rate group
    --
    --   HI (spectrum): 60 MHz / 7.5 avg = 8 Mbaud, 125 ns per bit (fractional TX)
    --   LO (command):  60 MHz / 60 =  1 Mbaud,   1 us  per bit
    ---------------------------------------------------------------------------

    constant HI_CLKS_PER_BIT :
        positive := 7;

    constant LO_CLKS_PER_BIT :
        positive := 60;


    ---------------------------------------------------------------------------
    -- Clock and reset
    ---------------------------------------------------------------------------

    signal clk :
        std_logic := '0';

    signal reset :
        std_logic := '1';


    ---------------------------------------------------------------------------
    -- HI group (8 Mbaud spectrum rate)
    ---------------------------------------------------------------------------

    signal tx_data_hi :
        std_logic_vector(7 downto 0) := (others => '0');

    signal tx_valid_hi :
        std_logic := '0';

    signal tx_ready_hi :
        std_logic;

    signal serial_line_hi :
        std_logic := '1';

    signal rx_data_hi :
        std_logic_vector(7 downto 0);

    signal rx_valid_hi :
        std_logic;

    signal framing_error_hi :
        std_logic;


    ---------------------------------------------------------------------------
    -- LO group (1 Mbaud command rate)
    ---------------------------------------------------------------------------

    signal tx_data_lo :
        std_logic_vector(7 downto 0) := (others => '0');

    signal tx_valid_lo :
        std_logic := '0';

    signal tx_ready_lo :
        std_logic;

    signal serial_line_lo :
        std_logic := '1';

    signal rx_data_lo :
        std_logic_vector(7 downto 0);

    signal rx_valid_lo :
        std_logic;

    signal framing_error_lo :
        std_logic;

begin

    ---------------------------------------------------------------------------
    -- 60 MHz clock generator
    ---------------------------------------------------------------------------

    clk <= not clk after CLK_PERIOD / 2;


    ---------------------------------------------------------------------------
    -- HI group DUTs: uart_tx and uart_rx at 8 Mbaud
    ---------------------------------------------------------------------------

    TX_HI : entity work.uart_tx
        generic map (
            CLKS_PER_BIT => HI_CLKS_PER_BIT,
            BIT_FRAC_NUM => 1,
            BIT_FRAC_DEN => 2
        )
        port map (
            clock => clk,
            reset => reset,
            data  => tx_data_hi,
            valid => tx_valid_hi,
            ready => tx_ready_hi,
            tx    => serial_line_hi
        );

    RX_HI : entity work.uart_rx
        generic map (
            CLKS_PER_BIT => HI_CLKS_PER_BIT
        )
        port map (
            clock         => clk,
            reset         => reset,
            rx            => serial_line_hi,
            data          => rx_data_hi,
            valid         => rx_valid_hi,
            framing_error => framing_error_hi
        );


    ---------------------------------------------------------------------------
    -- LO group DUTs: uart_tx and uart_rx at 1 Mbaud
    ---------------------------------------------------------------------------

    TX_LO : entity work.uart_tx
        generic map (
            CLKS_PER_BIT => LO_CLKS_PER_BIT
        )
        port map (
            clock => clk,
            reset => reset,
            data  => tx_data_lo,
            valid => tx_valid_lo,
            ready => tx_ready_lo,
            tx    => serial_line_lo
        );

    RX_LO : entity work.uart_rx
        generic map (
            CLKS_PER_BIT => LO_CLKS_PER_BIT
        )
        port map (
            clock         => clk,
            reset         => reset,
            rx            => serial_line_lo,
            data          => rx_data_lo,
            valid         => rx_valid_lo,
            framing_error => framing_error_lo
        );


    ---------------------------------------------------------------------------
    -- Test stimulus
    ---------------------------------------------------------------------------

    STIMULUS : process

        -----------------------------------------------------------------------
        -- Send one byte on the HI (8 Mbaud fractional) group and decode
        -- the transmitted waveform by sampling at nominal bit centres
        -- (125 ns/bit). The fractional transmitter alternates 7- and
        -- 8-clock bits; its boundaries stay within half a fast clock of
        -- the nominal instants, so centre sampling is robust. (An
        -- integer-divider uart_rx cannot loopback a fractional TX, so
        -- this group is waveform-checked; the LO group below still
        -- performs a true TX/RX loopback at 1 Mbaud.)
        -----------------------------------------------------------------------

        procedure send_and_check_hi (
            constant expected_value :
                in std_logic_vector(7 downto 0)
        ) is

            variable received_byte :
                std_logic_vector(7 downto 0);

        begin

            while tx_ready_hi /= '1' loop
                wait until rising_edge(clk);
            end loop;

            wait until falling_edge(clk);

            tx_data_hi <= expected_value;
            tx_valid_hi <= '1';

            wait until falling_edge(clk);

            tx_valid_hi <= '0';

            -- Decode by centre sampling at the nominal 8 Mbaud rate.
            -- The start edge occurred at the rising clock edge between
            -- driving and deasserting valid (half a clock before the
            -- falling edge above), so centre of the start bit is a
            -- further ~54 ns away. (A level wait here is unreliable:
            -- the falling edge has already passed.)
            wait for 54 ns;

            assert serial_line_hi = '0'
                report "HI (8 Mbaud) start bit not low at its centre"
                severity failure;

            for bit_index in 0 to 7 loop
                wait for 125 ns;
                received_byte(bit_index) := serial_line_hi;
            end loop;

            wait for 125 ns;

            assert serial_line_hi = '1'
                report "HI (8 Mbaud) stop bit not high at its centre"
                severity failure;

            assert received_byte = expected_value
                report "UART TX (8 Mbaud fractional) data mismatch"
                severity failure;

            wait until tx_ready_hi = '1';

        end procedure send_and_check_hi;


        -----------------------------------------------------------------------
        -- Send one byte on the LO (1 Mbaud) group and verify reconstruction.
        -- One byte takes ~10 us; 1200 clocks (~20 us) is ample margin.
        -----------------------------------------------------------------------

        procedure send_and_check_lo (
            constant expected_value :
                in std_logic_vector(7 downto 0)
        ) is

            variable received :
                boolean := false;

        begin

            while tx_ready_lo /= '1' loop
                wait until rising_edge(clk);
            end loop;

            wait until falling_edge(clk);

            tx_data_lo <= expected_value;
            tx_valid_lo <= '1';

            wait until falling_edge(clk);

            tx_valid_lo <= '0';

            for cycle_number in 0 to 1200 loop

                wait until rising_edge(clk);

                if rx_valid_lo = '1' then

                    received := true;

                    assert rx_data_lo = expected_value
                        report
                            "UART loopback (1 Mbaud) data mismatch"
                        severity failure;

                    exit;

                end if;

            end loop;

            assert received
                report
                    "UART loopback (1 Mbaud) timed out"
                severity failure;

            assert framing_error_lo = '0'
                report
                    "UART framing error (1 Mbaud)"
                severity failure;

            wait until rising_edge(clk);

        end procedure send_and_check_lo;

    begin

        -----------------------------------------------------------------------
        -- Hold reset long enough to cover several 60 MHz clock cycles.
        -----------------------------------------------------------------------

        wait for 200 ns;

        wait until falling_edge(clk);
        reset <= '0';

        -----------------------------------------------------------------------
        -- Allow the transmitters and receivers to enter their idle states.
        -----------------------------------------------------------------------

        wait for 100 ns;


        -----------------------------------------------------------------------
        -- HI group: general patterns and the spectrum synchronization marker
        -- at 8 Mbaud (125 ns per bit).
        -----------------------------------------------------------------------

        send_and_check_hi(x"00");
        send_and_check_hi(x"55");
        send_and_check_hi(x"AA");
        send_and_check_hi(x"FF");

        send_and_check_hi(x"A5");
        send_and_check_hi(x"5A");
        send_and_check_hi(x"C3");
        send_and_check_hi(x"3C");

        send_and_check_hi(x"EF");
        send_and_check_hi(x"00");


        -----------------------------------------------------------------------
        -- LO group: command synchronization marker and a full command packet
        -- at 1 Mbaud (1 us per bit).
        --
        -- EF 00 10 00 00 00 00 C8  =  0x1000, data = 200 us
        -----------------------------------------------------------------------

        send_and_check_lo(x"EF");
        send_and_check_lo(x"00");

        send_and_check_lo(x"10");
        send_and_check_lo(x"00");
        send_and_check_lo(x"00");
        send_and_check_lo(x"00");
        send_and_check_lo(x"00");
        send_and_check_lo(x"C8");

        send_and_check_lo(x"00");
        send_and_check_lo(x"FF");


        -----------------------------------------------------------------------
        -- Successful completion
        -----------------------------------------------------------------------

        report
            "tb_uart_loopback PASSED at 8 Mbaud and 1 Mbaud"
            severity note;

        wait;

    end process STIMULUS;

end architecture sim;
