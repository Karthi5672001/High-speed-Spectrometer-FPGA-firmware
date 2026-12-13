-------------------------------------------------------------------------------
-- FILE: 11_spectrometer_top.vhd
--
-- PURPOSE:
--   Top-level module for the Artix-7 spectrometer firmware.
--
-- ROLE IN THE FIRMWARE:
--
--   This module connects all major firmware blocks:
--
--       12 MHz board clock
--               |
--               v
--       Clocking Wizard
--          |          |
--       10 MHz      60 MHz
--          |          |
--          |          +--> Frame transmitter
--          |          +--> Spectrum UART transmitter
--          |          +--> Spectrum RAM read port
--          |
--          +--> Command UART receiver
--          +--> Command decoder
--          +--> Command controller (via command_cdc)
--          +--> Acquisition scheduler
--          +--> Detector integration controller
--
--   Command path (all on the 60 MHz fast clock until the CDC):
--
--       RX_USB -> uart_rx (1 Mbaud, 60 clocks/bit)
--              -> command_decoder -> command_cdc -> command_controller (10 MHz)
--
--   Spectrum path (60 MHz fast clock):
--
--       Python command
--           |
--           v
--       RX_USB
--           |
--           v
--       uart_rx
--           |
--           v
--       command_decoder (60 MHz)
--           |
--           v
--       command_cdc (60 MHz -> 10 MHz mailbox)
--           |
--           v
--       command_controller (10 MHz)
--           |
--           v
--       acquisition scheduler
--           |
--           v
--       detector_capture
--           |
--           v
--       dual-port spectrum RAM
--           |
--           v
--       frame_transmitter
--           |
--           v
--       uart_tx (6 Mbaud, 10 clocks/bit)
--           |
--           v
--       TX_USB
--           |
--           v
--       Python frame decoder
--
-- CLOCK DOMAINS:
--
--   sys_clk:
--       10 MHz command, scheduling, and detector-control clock.
--
--   fast_clk:
--       60 MHz spectrum-RAM read and UART-transmission clock.
--
--   GPIO36:
--       External 5 MHz detector/data clock used for ADC capture and RAM writes.
--
-- RESET:
--
--   Reset is asserted while the Clocking Wizard is not locked:
--
--       pll_reset <= not pll_locked;
--
--   reset_sync creates a separately synchronized reset for the 10 MHz and
--   60 MHz domains.
--
-- FRAME RATE:
--
--   The scheduler uses TARGET_FRAME_PERIOD_CYCLES (66,666 cycles at
--   10 MHz) to limit acquisition starts to 150 spectra per second
--   (frame interval approximately 6.667 ms). This version is the stable
--   6 Mbaud / 150 spectra/s baseline; do not raise it to 900 spectra/s
--   here.
--
-- UART HANDSHAKE:
--
--   frame_tx_ready prevents frame_transmitter from advancing twice before
--   uart_tx registers the current byte:
--
--       frame_tx_ready <= tx_ready and not tx_valid;
--
--   This correction prevents the alternate-byte loss observed in laboratory
--   testing.
-------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

use work.hardware_config.all;
use work.protocol_types.all;

entity spectrometer_top is
    port (
        GCLK, RX_USB : in std_logic;
        TX_USB       : out std_logic;

        GPIO1, GPIO21, GPIO22 : out std_logic;

        GPIO3, GPIO4, GPIO5, GPIO6, GPIO7, GPIO8 :
            in std_logic;

        GPIO9, GPIO10, GPIO11, GPIO12, GPIO13, GPIO14 :
            in std_logic;

        GPIO36 : in std_logic;

        LD0_R, LD0_G, LD0_B, LD1, LD2 :
            out std_logic
    );
end entity spectrometer_top;

architecture rtl of spectrometer_top is
    component pll is
        port (
            clk_out1 : out std_logic;
            clk_out2 : out std_logic;
            locked   : out std_logic;
            reset    : in  std_logic;
            clk_in1  : in  std_logic
        );
    end component;

    component blk_mem_gen_0 is
        port (
            clka  : in  std_logic;
            ena   : in  std_logic;
            wea   : in  std_logic_vector(0 downto 0);
            addra : in  std_logic_vector(8 downto 0);
            dina  : in  std_logic_vector(15 downto 0);
            douta : out std_logic_vector(15 downto 0);

            clkb  : in  std_logic;
            enb   : in  std_logic;
            web   : in  std_logic_vector(0 downto 0);
            addrb : in  std_logic_vector(8 downto 0);
            dinb  : in  std_logic_vector(15 downto 0);
            doutb : out std_logic_vector(15 downto 0)
        );
    end component;

    signal sys_clk, fast_clk, pll_locked :
        std_logic;

    signal pll_reset, sys_reset, fast_reset :
        std_logic;

    signal rx_byte_fast :
        std_logic_vector(7 downto 0);

    signal rx_valid_fast, rx_error_fast :
        std_logic;

    signal command_fast, command_sys :
        command_type := COMMAND_IDLE;

    signal command_cdc_ready :
        std_logic;

    signal run_enable, single_request, command_pulse :
        std_logic;

    signal integration_counts, command_count :
        unsigned(31 downto 0);

    signal test_mode :
        std_logic_vector(1 downto 0);

    signal frame_integration_counts :
        unsigned(31 downto 0) := (others => '0');

    signal frame_command_count :
        unsigned(31 downto 0) := (others => '0');

    signal capture_start :
        std_logic := '0';

    signal capture_busy, capture_done :
        std_logic;

    signal single_pending :
        std_logic := '0';

    signal run_enable_previous :
        std_logic := '0';

    signal frame_start :
        std_logic := '0';

    signal frame_busy :
        std_logic;

    signal frame_request_toggle_sys :
        std_logic := '0';

    signal frame_request_meta :
        std_logic := '0';

    signal frame_request_sync :
        std_logic := '0';

    signal frame_request_previous :
        std_logic := '0';

    signal frame_busy_meta :
        std_logic := '0';

    signal frame_busy_sys :
        std_logic := '0';

    signal frame_period :
        natural range 0 to TARGET_FRAME_PERIOD_CYCLES := 0;

    signal adc_bus :
        std_logic_vector(11 downto 0);

    signal ram_write_enable :
        std_logic;

    signal ram_write_enable_vector :
        std_logic_vector(0 downto 0);

    signal ram_write_address, ram_read_address :
        std_logic_vector(8 downto 0);

    signal ram_write_data, ram_read_data :
        std_logic_vector(15 downto 0);

    signal tx_byte :
        std_logic_vector(7 downto 0);

    signal tx_valid, tx_ready, frame_tx_ready :
        std_logic;

    signal command_seen, run_seen, capture_done_seen, tx_seen :
        std_logic := '0';

    attribute ASYNC_REG : string;

    attribute ASYNC_REG of frame_request_meta :
        signal is "TRUE";

    attribute ASYNC_REG of frame_request_sync :
        signal is "TRUE";

    attribute ASYNC_REG of frame_busy_meta :
        signal is "TRUE";

    attribute ASYNC_REG of frame_busy_sys :
        signal is "TRUE";
begin
    assert FAST_CLOCK_HZ mod COMMAND_BAUD = 0
        report "COMMAND_BAUD must divide FAST_CLOCK_HZ"
        severity failure;

    assert FAST_CLOCK_HZ mod SPECTRUM_BAUD = 0
        report "SPECTRUM_BAUD must divide FAST_CLOCK_HZ"
        severity failure;

    assert COMMAND_CLKS_PER_BIT = 60
        report "Unexpected command UART divisor"
        severity failure;

    assert FAST_CLKS_PER_BIT = 10
        report "Unexpected spectrum UART divisor"
        severity failure;

    frame_tx_ready <= tx_ready and not tx_valid;
    pll_reset      <= not pll_locked;

    ram_write_enable_vector(0) <= ram_write_enable;

    -- Clocking Wizard: 12 MHz in, 10 MHz (sys) + 60 MHz (fast) out.
    U_PLL : pll
        port map (
            clk_out1 => sys_clk,
            clk_out2 => fast_clk,
            locked   => pll_locked,
            reset    => '0',
            clk_in1  => GCLK
        );

    -- Per-domain reset release (async assert, sync deassert).
    U_SYS_RESET : entity work.reset_sync
        port map (
            clock       => sys_clk,
            async_reset => pll_reset,
            reset_out   => sys_reset
        );

    U_FAST_RESET : entity work.reset_sync
        port map (
            clock       => fast_clk,
            async_reset => pll_reset,
            reset_out   => fast_reset
        );

    -- Command receiver: 1 Mbaud (60 clocks/bit) on the 60 MHz fast clock.
    U_UART_RX : entity work.uart_rx
        generic map (
            CLKS_PER_BIT => COMMAND_CLKS_PER_BIT
        )
        port map (
            clock         => fast_clk,
            reset         => fast_reset,
            rx            => RX_USB,
            data          => rx_byte_fast,
            valid         => rx_valid_fast,
            framing_error => rx_error_fast
        );

    -- Reconstruct 8-byte command packets (fast domain).
    U_COMMAND_DECODER : entity work.command_decoder
        generic map (
            TIMEOUT_CYCLES => FAST_CLOCK_HZ / 100
        )
        port map (
            clock       => fast_clk,
            reset       => fast_reset,
            byte_in     => rx_byte_fast,
            byte_valid  => rx_valid_fast,
            command_out => command_fast
        );

    -- Request/acknowledge mailbox: 60 MHz command -> 10 MHz sys domain.
    U_COMMAND_CDC : entity work.command_cdc
        port map (
            source_clock        => fast_clk,
            source_reset        => fast_reset,
            source_command      => command_fast,
            source_ready        => command_cdc_ready,
            destination_clock   => sys_clk,
            destination_reset   => sys_reset,
            destination_command => command_sys
        );

    -- Apply commands (10 MHz): run control, integration, test mode.
    U_COMMAND_CONTROLLER : entity work.command_controller
        port map (
            clock              => sys_clk,
            reset              => sys_reset,
            command_in         => command_sys,
            run_enable         => run_enable,
            single_request     => single_request,
            integration_counts => integration_counts,
            test_mode          => test_mode,
            accepted_count     => command_count,
            command_pulse      => command_pulse
        );

    -- ADC bit ordering: GPIO3 = D0 (LSB) .. GPIO14 = D11 (MSB).
    adc_bus <=
        GPIO14 & GPIO13 & GPIO12 & GPIO11 &
        GPIO10 & GPIO9  & GPIO8  & GPIO7  &
        GPIO6  & GPIO5  & GPIO4  & GPIO3;

    -- Detector/ADC interface and capture into the spectrum RAM write port.
    U_DETECTOR_CAPTURE : entity work.detector_capture
        port map (
            sys_clock         => sys_clk,
            sys_reset         => sys_reset,
            start             => capture_start,
            integration_counts => integration_counts,
            data_clock        => GPIO36,
            adc_data          => adc_bus,
            test_mode         => test_mode,
            dev_clock         => GPIO22,
            dev_start         => GPIO21,
            adc_clock         => GPIO1,
            busy              => capture_busy,
            done_pulse        => capture_done,
            ram_we            => ram_write_enable,
            ram_addr          => ram_write_address,
            ram_data          => ram_write_data
        );

    -- Spectrum RAM (Port A: detector writes; Port B: frame reads).
    U_SPECTRUM_RAM : blk_mem_gen_0
        port map (
            clka  => GPIO36,
            ena   => '1',
            wea   => ram_write_enable_vector,
            addra => ram_write_address,
            dina  => ram_write_data,
            douta => open,

            clkb  => fast_clk,
            enb   => '1',
            web   => "0",
            addrb => ram_read_address,
            dinb  => x"0000",
            doutb => ram_read_data
        );

    -- Build/transmit one 600-byte frame from the selected buffer.
    U_FRAME_TRANSMITTER : entity work.frame_transmitter
        port map (
            clock              => fast_clk,
            reset              => fast_reset,
            start              => frame_start,
            integration_counts => frame_integration_counts,
            command_count      => frame_command_count,
            busy               => frame_busy,
            done_pulse         => open,
            ram_addr           => ram_read_address,
            ram_data           => ram_read_data,
            tx_data            => tx_byte,
            tx_valid           => tx_valid,
            tx_ready           => frame_tx_ready
        );

    -- Spectrum transmitter on the 60 MHz fast clock (baud per version config).
    U_UART_TX : entity work.uart_tx
        generic map (
            CLKS_PER_BIT => FAST_CLKS_PER_BIT
        )
        port map (
            clock => fast_clk,
            reset => fast_reset,
            data  => tx_byte,
            valid => tx_valid,
            ready => tx_ready,
            tx    => TX_USB
        );

    ACQUISITION_SCHEDULER : process(sys_clk)
    begin
        if rising_edge(sys_clk) then
            capture_start <= '0';

            frame_busy_meta <= frame_busy;
            frame_busy_sys  <= frame_busy_meta;

            if sys_reset = '1' then
                -- Delay the first acquisition by one 150 spectra/s period.
                frame_period <= 0;

                frame_request_toggle_sys <= '0';
                single_pending          <= '0';
                run_enable_previous     <= '0';

                frame_integration_counts <=
                    us_to_counts(DEFAULT_INTEGRATION_US);

                frame_command_count <=
                    (others => '0');

                command_seen      <= '0';
                run_seen          <= '0';
                capture_done_seen <= '0';
            else
                run_enable_previous <= run_enable;

                if command_pulse = '1' then
                    command_seen <= '1';
                end if;

                if run_enable = '1' then
                    run_seen <= '1';
                end if;

                -- Hold the frame-period counter at zero while nothing is
                -- armed (run_enable = '0' and single_pending = '0'). This
                -- guarantees that the first acquisition requested by the
                -- host waits a full frame period (about 6.67 ms at 150
                -- spectra/s) before it starts. That delay is the window in
                -- which the host switches the serial port from 1 Mbaud to
                -- 6 Mbaud, so the first frame is never transmitted before
                -- the host is listening at the spectrum rate.
                if run_enable = '0' and single_pending = '0' then
                    frame_period <= 0;
                elsif frame_period < TARGET_FRAME_PERIOD_CYCLES then
                    frame_period <= frame_period + 1;
                end if;

                -- Request-triggered period resets. These assignments are
                -- placed after the ordinary increment above, so in this
                -- process they override that increment (last assignment
                -- wins):
                --
                --   * rising edge of continuous acquisition
                --     (run_enable = '1' and run_enable_previous = '0')
                --     restarts the frame period, giving the host a full
                --     period to switch baud after sending the start cmd;
                --   * a new single-frame request latches single_pending
                --     until the acquisition actually begins and likewise
                --     restarts the frame period.
                if run_enable = '1' and run_enable_previous = '0' then
                    frame_period <= 0;
                end if;

                if single_request = '1' then
                    single_pending <= '1';
                    frame_period   <= 0;
                end if;

                -- Start an acquisition only when armed, the detector
                -- capture is idle, frame transmission is idle (capture
                -- and transmission never intentionally overlap), and a
                -- full frame period has elapsed. The single_request /
                -- rising-edge guards prevent a same-cycle start that
                -- would use the pre-edge frame_period value and bypass
                -- the request-triggered reset above. single_pending is
                -- cleared here, when the acquisition begins, and nowhere
                -- else.
                if
                    (run_enable = '1' or single_pending = '1') and
                    single_request = '0' and
                    not (run_enable = '1' and
                         run_enable_previous = '0') and
                    capture_busy = '0' and
                    frame_busy_sys = '0' and
                    frame_period >= TARGET_FRAME_PERIOD_CYCLES
                then
                    capture_start  <= '1';
                    frame_period   <= 0;
                    single_pending <= '0';
                end if;

                if capture_done = '1' then
                    capture_done_seen <= '1';

                    frame_integration_counts <=
                        integration_counts;

                    frame_command_count <=
                        command_count;

                    frame_request_toggle_sys <=
                        not frame_request_toggle_sys;
                end if;
            end if;
        end if;
    end process ACQUISITION_SCHEDULER;

    FRAME_REQUEST_CDC : process(fast_clk)
    begin
        if rising_edge(fast_clk) then
            frame_start <= '0';

            if fast_reset = '1' then
                frame_request_meta     <= '0';
                frame_request_sync     <= '0';
                frame_request_previous <= '0';
                tx_seen                <= '0';
            else
                if tx_valid = '1' then
                    tx_seen <= '1';
                end if;

                frame_request_meta     <= frame_request_toggle_sys;
                frame_request_sync     <= frame_request_meta;
                frame_request_previous <= frame_request_sync;

                if frame_request_sync /=
                   frame_request_previous
                then
                    frame_start <= '1';
                end if;
            end if;
        end if;
    end process FRAME_REQUEST_CDC;

    -- Verify polarity against the physical board/XDC.
    LD0_R <= tx_seen;
    LD0_G <= run_seen;
    LD0_B <= capture_done_seen;
    LD1   <= command_seen;
    LD2   <= capture_done_seen;
end architecture rtl;
